import { Component, OnInit, computed, inject, signal } from '@angular/core';
import { DatePipe } from '@angular/common';
import { ActivatedRoute, Router, RouterLink } from '@angular/router';
import { ButtonModule } from 'primeng/button';
import { TableModule } from 'primeng/table';
import { SkeletonModule } from 'primeng/skeleton';
import { ORDER_STATUS_LABELS, ORDER_STATUS_SEVERITY } from '../../../../core/models/domain';
import { NotifyService } from '../../../../core/services/notify.service';
import { AuthService } from '../../../../core/auth/auth.service';
import { PageHeader } from '../../../../shared/components/page-header/page-header';
import { StatCard } from '../../../../shared/components/stat-card/stat-card';
import { StatusTag } from '../../../../shared/components/status-tag/status-tag';
import { EmptyState } from '../../../../shared/components/empty-state/empty-state';
import { MoneyPipe, formatMoney } from '../../../../shared/pipes/money.pipe';
import { daysUntil } from '../../../../shared/utils/format';
import { fromIsoDate } from '../../../../shared/utils/db';
import { ChartCard, ChartSeries, ChartSummary } from '../../components/chart-card/chart-card';
import { MarketTicker } from '../../components/market-ticker/market-ticker';
import { Period, PeriodFilter, periodLabel, presetPeriod } from '../../components/period-filter/period-filter';
import { DashboardData, DashboardService } from '../../services/dashboard.service';

/** Paleta categórica validada (CVD y contraste) — ver skill dataviz / docs. */
const SERIES = { primary: '#2a78d6', secondary: '#eb6834' };
/** Orden categórico fijo (nunca ciclado); el 6.º segmento de la dona es siempre "Otros". */
const CATEGORICAL = ['#2a78d6', '#eb6834', '#1baf7a', '#eda100', '#e87ba4'];
const OTHER = '#a9a69e';
/** Rampa ordinal azul (250→600) para etapas: más oscuro = más avanzado en el flujo. */
const ORDINAL = ['#86b6ef', '#6da7ec', '#5598e7', '#3987e5', '#2a78d6', '#256abf', '#1c5cab', '#184f95'];

const ordinal = (n: number) =>
  Array.from({ length: n }, (_, i) => ORDINAL[n === 1 ? ORDINAL.length - 1 : Math.round((i * (ORDINAL.length - 1)) / (n - 1))]);
const sum = (xs: number[]) => xs.reduce((a, b) => a + Number(b), 0);
const MONTHS = ['ene', 'feb', 'mar', 'abr', 'may', 'jun', 'jul', 'ago', 'sep', 'oct', 'nov', 'dic'];

const compactMoney = (v: number) =>
  v >= 1000 ? `S/ ${(v / 1000).toLocaleString('es-PE', { maximumFractionDigits: 1 })} mil` : formatMoney(v);
const integer = (v: number) => String(Math.round(v));
const ISO = /^d{4}-d{2}-d{2}$/;

/** "▲ 12% vs. 1 – 30 oct 2026"; sin base de comparación, solo el periodo anterior. */
function delta(current: number, previous: number, prevLabel: string): string {
  if (!previous) return current ? `Sin movimiento en ${prevLabel}` : '';
  const pct = Math.round(((current - previous) / previous) * 100);
  const arrow = pct > 0 ? '▲' : pct < 0 ? '▼' : '=';
  return `${arrow} ${Math.abs(pct)}% vs. ${prevLabel}`;
}

@Component({
  selector: 'app-dashboard',
  imports: [DatePipe, RouterLink, ButtonModule, TableModule, SkeletonModule, PageHeader, StatCard, StatusTag, EmptyState, MoneyPipe, ChartCard, MarketTicker, PeriodFilter],
  templateUrl: './dashboard.html',
  styleUrl: './dashboard.scss',
})
export class Dashboard implements OnInit {
  private readonly service = inject(DashboardService);
  private readonly notify = inject(NotifyService);
  private readonly route = inject(ActivatedRoute);
  private readonly router = inject(Router);
  protected readonly auth = inject(AuthService);

  /** Periodo del filtro; se lee de ?desde=&hasta= y por defecto es el mes en curso. */
  protected readonly period = signal<Period>(this.initialPeriod());
  protected readonly periodText = computed(() => periodLabel(this.period().from, this.period().to));
  private readonly prevText = computed(() => {
    const p = this.data()?.period;
    return p ? periodLabel(p.prev_from, p.prev_to) : '';
  });

  protected readonly data = signal<DashboardData | null>(null);
  protected readonly loading = signal(true);
  protected readonly labels = ORDER_STATUS_LABELS;
  protected readonly severities = ORDER_STATUS_SEVERITY;
  protected readonly money = formatMoney;

  /** Monto en soles y, si hay pedidos en dólares, también su monto en US$. */
  protected withUsd(pen: number, usd: number | null | undefined): string {
    return Number(usd) ? `${formatMoney(pen)} · ${formatMoney(usd, 'USD')}` : formatMoney(pen);
  }
  protected readonly compactMoney = compactMoney;
  protected readonly integer = integer;
  protected readonly today = new Date();

  protected readonly salesHint = computed(() => {
    const k = this.data()?.kpis;
    return k ? delta(Number(k.sales_period), Number(k.sales_prev), this.prevText()) || `${k.orders_period} pedido(s) en el periodo` : '';
  });

  protected readonly collectedHint = computed(() => {
    const k = this.data()?.kpis;
    if (!k) return '';
    const rate = Number(k.sales_period) ? `Cobranza ${Math.round((Number(k.collected_period) / Number(k.sales_period)) * 100)}%` : '';
    return [rate, delta(Number(k.collected_period), Number(k.collected_prev), this.prevText())].filter(Boolean).join(' · ');
  });

  protected readonly statusChart = computed(() => {
    const rows = this.data()?.orders_by_status ?? [];
    const values = rows.map((r) => r.count);
    return {
      labels: rows.map((r) => ORDER_STATUS_LABELS[r.status] ?? r.status),
      series: [{ label: 'Pedidos', values, color: SERIES.primary }] as ChartSeries[],
      summary: [{ label: 'Total de pedidos', value: integer(sum(values)) }] as ChartSummary[],
    };
  });

  protected readonly salesChart = computed(() => {
    const rows = this.data()?.sales_trend ?? [];
    const weekly = this.data()?.period.granularity === 'week';
    const sales = rows.map((r) => Number(r.sales));
    const collected = rows.map((r) => Number(r.collected));
    const totalSales = sum(sales);
    const totalCollected = sum(collected);
    return {
      title: weekly ? 'Ventas y cobranza por semana · con IGV' : 'Ventas y cobranza por mes · con IGV',
      labels: rows.map((r) => {
        const a = fromIsoDate(r.from)!;
        const b = fromIsoDate(r.to)!;
        if (!weekly) return `${MONTHS[a.getMonth()]} ${String(a.getFullYear()).slice(2)}`;
        return a.getMonth() === b.getMonth()
          ? `${a.getDate()}–${b.getDate()} ${MONTHS[a.getMonth()]}`
          : `${a.getDate()} ${MONTHS[a.getMonth()]}–${b.getDate()} ${MONTHS[b.getMonth()]}`;
      }),
      series: [
        { label: 'Ventas con IGV (S/)', values: sales, color: SERIES.primary },
        { label: 'Cobrado con IGV (S/)', values: collected, color: SERIES.secondary },
      ] as ChartSeries[],
      summary: [
        { label: 'Ventas del periodo', value: formatMoney(totalSales), color: SERIES.primary },
        { label: 'Cobrado', value: formatMoney(totalCollected), color: SERIES.secondary },
        { label: 'Tasa de cobranza', value: totalSales ? `${Math.round((totalCollected / totalSales) * 100)}%` : '—' },
      ] as ChartSummary[],
    };
  });

  /** Parte-de-todo: hasta 6 segmentos; si hay más, los 5 principales y el resto en "Otros". */
  protected readonly serviceChart = computed(() => {
    const rows = [...(this.data()?.orders_by_service ?? [])].filter((r) => r.count > 0).sort((a, b) => b.count - a.count);
    const fold = rows.length > 6;
    const top = fold ? rows.slice(0, 5) : rows;
    const labels = top.map((r) => r.service);
    const values = top.map((r) => r.count);
    const colors = top.map((_, i) => CATEGORICAL[i] ?? OTHER);
    if (fold) {
      labels.push('Otros');
      values.push(sum(rows.slice(5).map((r) => r.count)));
      colors.push(OTHER);
    }
    return { labels, series: [{ label: 'Pedidos', values, color: colors }] as ChartSeries[] };
  });

  protected readonly stageChart = computed(() => {
    const rows = [...(this.data()?.production_by_stage ?? [])].sort((a, b) => a.position - b.position);
    const values = rows.map((r) => r.count);
    return {
      labels: rows.map((r) => r.stage),
      series: [{ label: 'Pedidos en la etapa', values, color: ordinal(rows.length) }] as ChartSeries[],
      summary: [{ label: 'En taller', value: integer(sum(values)) }] as ChartSummary[],
    };
  });

  protected readonly alertCount = computed(() => {
    const a = this.data()?.alerts;
    return a ? a.overdue.length + a.pending_quotations.length + a.pending_payments.length + a.upcoming.length : 0;
  });

  ngOnInit(): void {
    void this.load();
  }

  protected setPeriod(p: Period): void {
    this.period.set(p);
    const current = presetPeriod('month');
    const isDefault = p.from === current.from && p.to === current.to;
    void this.router.navigate([], { queryParams: isDefault ? {} : { desde: p.from, hasta: p.to }, replaceUrl: true });
    void this.load();
  }

  private initialPeriod(): Period {
    const q = this.route.snapshot.queryParamMap;
    const from = q.get('desde');
    const to = q.get('hasta');
    return from && to && ISO.test(from) && ISO.test(to) && from <= to ? { from, to } : presetPeriod('month');
  }

  protected async load(): Promise<void> {
    this.loading.set(true);
    const p = this.period();
    try {
      const data = await this.service.load(p.from, p.to);
      // Si mientras cargaba se eligió otro periodo, se descarta esta respuesta.
      if (p === this.period()) this.data.set(data);
    } catch (err) {
      this.notify.error(err, 'No se pudo cargar el dashboard.');
    } finally {
      if (p === this.period()) this.loading.set(false);
    }
  }

  protected daysLabel(iso: string): string {
    const d = daysUntil(iso) ?? 0;
    if (d < 0) return `atrasado ${-d} día(s)`;
    if (d === 0) return 'hoy';
    if (d === 1) return 'mañana';
    return `en ${d} días`;
  }

  protected isLate(iso: string): boolean {
    return (daysUntil(iso) ?? 0) < 0;
  }
}
