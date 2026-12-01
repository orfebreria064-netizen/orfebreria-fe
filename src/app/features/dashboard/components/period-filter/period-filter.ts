import { Component, computed, effect, input, output, signal } from '@angular/core';
import { FormsModule } from '@angular/forms';
import { DatePickerModule } from 'primeng/datepicker';
import { SelectButtonModule } from 'primeng/selectbutton';
import { endOfToday, fromIsoDate, toIsoDate } from '../../../../shared/utils/db';

export interface Period {
  /** yyyy-mm-dd, ambos incluidos. */
  from: string;
  to: string;
}

type Preset = 'month' | 'prev' | 'quarter' | 'year' | 'custom';

const MONTHS = ['ene', 'feb', 'mar', 'abr', 'may', 'jun', 'jul', 'ago', 'sep', 'oct', 'nov', 'dic'];

/** Rango de cada atajo, calculado respecto de hoy. "Este mes", "3 meses" y "Este año" llegan hasta hoy. */
export function presetPeriod(p: Exclude<Preset, 'custom'>, today = new Date()): Period {
  const y = today.getFullYear();
  const m = today.getMonth();
  const iso = (d: Date) => toIsoDate(d)!;
  switch (p) {
    case 'month':
      return { from: iso(new Date(y, m, 1)), to: iso(today) };
    case 'prev':
      return { from: iso(new Date(y, m - 1, 1)), to: iso(new Date(y, m, 0)) };
    case 'quarter':
      return { from: iso(new Date(y, m - 2, 1)), to: iso(today) };
    case 'year':
      return { from: iso(new Date(y, 0, 1)), to: iso(today) };
  }
}

/** "1 – 30 nov 2026", "1 sep – 1 dic 2026", "15 dic 2025 – 10 ene 2026". */
export function periodLabel(from: string, to: string): string {
  const a = fromIsoDate(from)!;
  const b = fromIsoDate(to)!;
  const d = (x: Date) => `${x.getDate()} ${MONTHS[x.getMonth()]}`;
  if (from === to) return `${d(a)} ${a.getFullYear()}`;
  if (a.getFullYear() !== b.getFullYear()) return `${d(a)} ${a.getFullYear()} – ${d(b)} ${b.getFullYear()}`;
  if (a.getMonth() === b.getMonth()) return `${a.getDate()} – ${d(b)} ${b.getFullYear()}`;
  return `${d(a)} – ${d(b)} ${b.getFullYear()}`;
}

/**
 * Filtro de periodo del dashboard: atajos (este mes, mes anterior, 3 meses, este año)
 * o un rango personalizado. Emite el rango en ISO; la página lo refleja en la URL.
 */
@Component({
  selector: 'app-period-filter',
  imports: [FormsModule, DatePickerModule, SelectButtonModule],
  template: `
    <div class="period" role="group" aria-label="Periodo del dashboard">
      <p-selectbutton
        [options]="presets"
        [ngModel]="preset()"
        (ngModelChange)="choose($event)"
        optionLabel="label"
        optionValue="value"
        [allowEmpty]="false"
        size="small"
        ariaLabelledBy="period-caption"
      />
      @if (preset() === 'custom') {
        <p-datepicker
          [(ngModel)]="range"
          (onSelect)="pickRange()"
          selectionMode="range"
          dateFormat="dd/mm/yy"
          placeholder="Desde – hasta"
          [maxDate]="maxDate"
          [readonlyInput]="true"
          [showIcon]="true"
          iconDisplay="input"
          size="small"
          ariaLabel="Rango de fechas"
        />
      }
      <span id="period-caption" class="period__label">
        <i class="pi pi-calendar" aria-hidden="true"></i>
        {{ label() }}
      </span>
    </div>
  `,
  styles: `
    .period {
      display: flex;
      flex-wrap: wrap;
      align-items: center;
      gap: 0.6rem 0.75rem;
      padding: 0.6rem 0.75rem;
      margin-bottom: var(--app-gap);
      background: var(--p-surface-0);
      border: 1px solid var(--p-surface-200);
      border-radius: var(--app-radius);
    }
    .period__label {
      display: inline-flex;
      align-items: center;
      gap: 0.4rem;
      margin-left: auto;
      font-size: 0.875rem;
      font-weight: 600;
      color: var(--p-surface-800);
      font-variant-numeric: tabular-nums;
    }
    .period__label i {
      color: var(--p-primary-600);
    }
    @media (max-width: 767px) {
      .period__label {
        margin-left: 0;
        width: 100%;
      }
    }
  `,
})
export class PeriodFilter {
  readonly value = input.required<Period>();
  readonly changed = output<Period>();

  protected readonly presets: { label: string; value: Preset }[] = [
    { label: 'Este mes', value: 'month' },
    { label: 'Mes anterior', value: 'prev' },
    { label: 'Últimos 3 meses', value: 'quarter' },
    { label: 'Este año', value: 'year' },
    { label: 'Personalizado', value: 'custom' },
  ];
  protected readonly maxDate = endOfToday();
  protected range: Date[] | null = null;
  /** Atajo elegido explícitamente como "Personalizado" (aunque el rango coincida con otro atajo). */
  private readonly forceCustom = signal(false);

  /** Atajo que coincide con el periodo actual; si no coincide ninguno, "Personalizado". */
  protected readonly preset = computed<Preset>(() => {
    if (this.forceCustom()) return 'custom';
    const v = this.value();
    for (const p of ['month', 'prev', 'quarter', 'year'] as const) {
      const r = presetPeriod(p);
      if (r.from === v.from && r.to === v.to) return p;
    }
    return 'custom';
  });

  protected readonly label = computed(() => periodLabel(this.value().from, this.value().to));

  constructor() {
    // Al abrir "Personalizado", el selector de rango muestra el periodo actual.
    effect(() => {
      const v = this.value();
      this.range = [fromIsoDate(v.from)!, fromIsoDate(v.to)!];
    });
  }

  protected choose(p: Preset): void {
    if (p === 'custom') {
      this.forceCustom.set(true);
      return;
    }
    this.forceCustom.set(false);
    this.changed.emit(presetPeriod(p));
  }


  protected pickRange(): void {
    const [a, b] = this.range ?? [];
    if (a && b) this.changed.emit({ from: toIsoDate(a)!, to: toIsoDate(b)! });
  }
}
