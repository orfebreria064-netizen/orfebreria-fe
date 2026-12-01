import { Injectable, inject } from '@angular/core';
import type { Worksheet } from 'exceljs';
import { LookupService } from '../../../core/services/lookup.service';
import { formatMoney } from '../../../shared/pipes/money.pipe';
import { createPdf } from '../../../shared/pdf/pdf-kit';
import {
  FLUORESCENCE_LABELS,
  GEM_SHAPE_LABELS,
  GEM_TYPE_LABELS,
  GRADE_SHORT,
  Gem,
  METAL_COLOR_LABELS,
  PIECE_STATUS_LABELS,
  PRODUCT_CATEGORY_LABELS,
  PieceStatus,
  Product,
  gemSummary,
} from './inventory.service';

/**
 * Exportación de la vitrina (joyas y piedras) a Excel y PDF, sin fotos.
 * Los precios de la vitrina se registran sin IGV (el IGV se suma en el pedido); aquí se exportan con
 * IGV incluido según la tasa de Configuración. En Excel también va el precio sin IGV como referencia.
 * Mismo diseño en ambos formatos: encabezado con logo, franja de indicadores, tabla con el estado
 * coloreado, totales por moneda y un resumen por categoría (joyas) o por tipo de piedra.
 * ExcelJS y jsPDF se cargan bajo demanda.
 */

type Kind = 'text' | 'int' | 'qty' | 'carat' | 'money' | 'pct' | 'status';
type Currency = 'PEN' | 'USD';

interface Col<T> {
  header: string;
  kind: Kind;
  get: (r: T) => string | number | null | undefined;
  /** Ancho en Excel (caracteres). */
  width: number;
  /** Peso relativo del ancho en el PDF (0 = no va en el PDF). */
  pdf?: number;
  /** Encabezado corto para el PDF, si el de Excel no cabe. */
  short?: string;
  /** false = solo va en el PDF (p. ej. columnas que en Excel van separadas). */
  excel?: boolean;
  /** 'sum' suma todas las filas; 'money' suma por moneda. */
  total?: 'sum' | 'money';
}

interface Kpi {
  label: string;
  value: string;
}

interface Sheet<T> {
  title: string;
  fileName: string;
  filters: string;
  rows: T[];
  cols: Col<T>[];
  currency: (r: T) => Currency;
  status: (r: T) => PieceStatus;
  kpis: Kpi[];
  /** Resumen agrupado: encabezado de la agrupación y clave de cada fila. */
  group: { header: string; key: (r: T) => string; units: (r: T) => number; carats?: (r: T) => number; value: (r: T) => number };
}

const INK: [number, number, number] = [31, 36, 48];
const GOLD: [number, number, number] = [176, 138, 58];
const MUTED: [number, number, number] = [110, 110, 110];
const TILE: [number, number, number] = [247, 243, 234];
const ZEBRA: [number, number, number] = [249, 248, 245];

const hex = (c: [number, number, number]) => 'FF' + c.map((x) => x.toString(16).padStart(2, '0')).join('').toUpperCase();

/** Colores del estado (fondo suave + texto oscuro): nunca solo color, siempre con la etiqueta. */
const STATUS_STYLE: Record<PieceStatus, { bg: [number, number, number]; fg: [number, number, number] }> = {
  STOCK: { bg: [232, 245, 236], fg: [30, 123, 69] },
  RESERVADO: { bg: [255, 244, 219], fg: [138, 90, 0] },
  RESERVADA: { bg: [255, 244, 219], fg: [138, 90, 0] },
  VENDIDO: { bg: [238, 238, 238], fg: [85, 85, 85] },
  VENDIDA: { bg: [238, 238, 238], fg: [85, 85, 85] },
  DEVUELTA: { bg: [238, 238, 238], fg: [85, 85, 85] },
  MONTADA: { bg: [230, 241, 251], fg: [28, 92, 171] },
  BAJA: { bg: [252, 232, 232], fg: [179, 38, 30] },
};

const qtyFmt = new Intl.NumberFormat('es-PE', { minimumFractionDigits: 2, maximumFractionDigits: 2 });
const caratFmt = new Intl.NumberFormat('es-PE', { minimumFractionDigits: 2, maximumFractionDigits: 3 });
const intFmt = new Intl.NumberFormat('es-PE');
const XL_MONEY: Record<Currency, string> = { PEN: '"S/" #,##0.00', USD: '"US$" #,##0.00' };

const n = (v: unknown): number => Number(v ?? 0);
const round2 = (v: number) => Math.round(v * 100) / 100;
const stamp = () => new Date().toLocaleString('es-PE', { day: '2-digit', month: '2-digit', year: 'numeric', hour: '2-digit', minute: '2-digit' });
const fileStamp = () => {
  const d = new Date();
  const p = (x: number) => String(x).padStart(2, '0');
  return `${d.getFullYear()}${p(d.getMonth() + 1)}${p(d.getDate())}`;
};

/** "S/ 12,500.00 · US$ 3,200.00" con las monedas que tengan monto. */
function byCurrency<T>(rows: T[], currency: (r: T) => Currency, value: (r: T) => number): string {
  const pen = rows.filter((r) => currency(r) === 'PEN').reduce((a, r) => a + value(r), 0);
  const usd = rows.filter((r) => currency(r) === 'USD').reduce((a, r) => a + value(r), 0);
  if (!usd) return formatMoney(pen);
  return pen ? `${formatMoney(pen)} · ${formatMoney(usd, 'USD')}` : formatMoney(usd, 'USD');
}

function dims(g: Gem): string {
  const d = [g.length_mm, g.width_mm, g.depth_mm].filter((x) => x != null);
  return d.length ? d.map((x) => Number(x).toFixed(2)).join(' × ') : '';
}

function productGems(p: Product): string {
  return (p.gems ?? [])
    .map((g) => (g.gem ? gemSummary(g.gem) : `${g.quantity} ${g.description ?? ''}${g.total_carat ? ` (${g.total_carat} ct)` : ''}`.trim()))
    .join('; ');
}

@Injectable({ providedIn: 'root' })
export class VitrinaExportService {
  private readonly lookups = inject(LookupService);

  // ------------------------------------------------------------ definiciones

  private productSheet(rows: Product[], filters: string, withCost: boolean, rate: number): Sheet<Product> {
    const gross = (p: Product) => round2(n(p.price) * (1 + rate / 100));
    const value = (p: Product) => gross(p) * n(p.quantity);
    const cols: Col<Product>[] = [
      { header: 'Código', kind: 'text', get: (p) => p.code, width: 11, pdf: 8 },
      { header: 'Joya', kind: 'text', get: (p) => p.name, width: 30, pdf: 19 },
      { header: 'Categoría', kind: 'text', get: (p) => PRODUCT_CATEGORY_LABELS[p.category], width: 16, pdf: 11 },
      { header: 'Metal', kind: 'text', get: (p) => [p.metal, p.metal_color ? METAL_COLOR_LABELS[p.metal_color].toLowerCase() : null].filter(Boolean).join(' '), width: 18, pdf: 12 },
      { header: 'Peso (g)', kind: 'qty', get: (p) => p.weight_g, width: 10, pdf: 7 },
      { header: 'Talla', kind: 'text', get: (p) => p.size, width: 8 },
      { header: 'Piedras', kind: 'text', get: (p) => productGems(p), width: 40, pdf: 20 },
      { header: 'Estado', kind: 'status', get: (p) => PIECE_STATUS_LABELS[p.status], width: 13, pdf: 10 },
      { header: 'Pedido', kind: 'text', get: (p) => p.order?.number, width: 13 },
      { header: 'Cant.', kind: 'int', get: (p) => p.quantity, width: 7, pdf: 6, total: 'sum' },
      { header: 'Moneda', kind: 'text', get: (p) => p.currency, width: 8 },
      { header: 'Precio sin IGV', kind: 'money', get: (p) => p.price, width: 15, pdf: 11.5 },
      { header: 'Precio con IGV', kind: 'money', get: gross, width: 15, pdf: 11.5 },
      { header: 'Valor sin IGV', kind: 'money', get: (p) => n(p.price) * n(p.quantity), width: 16, pdf: 12.5, total: 'money' },
      { header: 'Valor con IGV', kind: 'money', get: value, width: 16, pdf: 12.5, total: 'money' },
    ];
    if (withCost) {
      cols.push(
        { header: 'Costo unit.', kind: 'money', get: (p) => p.cost || null, width: 14, pdf: 12.5 },
        { header: 'Margen', kind: 'pct', get: (p) => (n(p.price) && n(p.cost) ? (n(p.price) - n(p.cost)) / n(p.price) : null), width: 9, pdf: 8 },
      );
    }
    const stock = rows.filter((p) => p.status === 'STOCK');
    return {
      title: 'Vitrina · Joyas',
      fileName: `vitrina-joyas-${fileStamp()}`,
      filters,
      rows,
      cols,
      currency: (p) => p.currency,
      status: (p) => p.status,
      kpis: [
        { label: 'Joyas · unidades disponibles', value: `${intFmt.format(rows.length)} · ${intFmt.format(stock.reduce((a, p) => a + n(p.quantity), 0))} und.` },
        { label: 'Valor de venta sin IGV', value: byCurrency(rows, (p) => p.currency, (p) => n(p.price) * n(p.quantity)) },
        { label: 'Valor de venta con IGV', value: byCurrency(rows, (p) => p.currency, value) },
        withCost
          ? { label: 'Costo total', value: byCurrency(rows, (p) => p.currency, (p) => n(p.cost) * n(p.quantity)) }
          : { label: 'Peso total de metal', value: `${qtyFmt.format(rows.reduce((a, p) => a + n(p.weight_g) * Math.max(n(p.quantity), 1), 0))} g` },
      ],
      group: { header: 'Categoría', key: (p) => PRODUCT_CATEGORY_LABELS[p.category], units: (p) => n(p.quantity), value },
    };
  }

  private gemSheet(rows: Gem[], filters: string, withCost: boolean, rate: number): Sheet<Gem> {
    const gross = (g: Gem) => round2(n(g.price) * (1 + rate / 100));
    const value = (g: Gem) => gross(g) * n(g.quantity);
    const cols: Col<Gem>[] = [
      { header: 'Código', kind: 'text', get: (g) => g.code, width: 11, pdf: 9.5 },
      { header: 'Piedra', kind: 'text', get: (g) => GEM_TYPE_LABELS[g.gem_type], width: 13, pdf: 11 },
      { header: 'Forma', kind: 'text', get: (g) => GEM_SHAPE_LABELS[g.shape], width: 13, pdf: 11 },
      { header: 'Quilates', short: 'Quil.', kind: 'carat', get: (g) => g.carat, width: 10, pdf: 8, total: 'sum' },
      { header: 'Color', kind: 'text', get: (g) => g.color, width: 9, pdf: 6.5 },
      { header: 'Claridad', short: 'Clar.', kind: 'text', get: (g) => g.clarity, width: 9, pdf: 7 },
      { header: 'Talla', kind: 'text', get: (g) => (g.cut_grade ? GRADE_SHORT[g.cut_grade] : null), width: 7 },
      { header: 'Pulido', kind: 'text', get: (g) => (g.polish ? GRADE_SHORT[g.polish] : null), width: 7 },
      { header: 'Simetría', kind: 'text', get: (g) => (g.symmetry ? GRADE_SHORT[g.symmetry] : null), width: 8 },
      {
        header: 'Talla / Pul. / Sim.',
        kind: 'text',
        get: (g) => (g.cut_grade || g.polish || g.symmetry ? [g.cut_grade, g.polish, g.symmetry].map((x) => (x ? GRADE_SHORT[x] : '—')).join('/') : null),
        width: 0,
        pdf: 11,
        excel: false,
      },
      { header: 'Fluorescencia', short: 'Fluor.', kind: 'text', get: (g) => (g.fluorescence ? FLUORESCENCE_LABELS[g.fluorescence] : null), width: 13, pdf: 9 },
      { header: 'Medidas (mm)', kind: 'text', get: (g) => dims(g), width: 18, pdf: 11.5 },
      { header: 'Certificado', kind: 'text', get: (g) => [g.lab, g.certificate_number].filter(Boolean).join(' '), width: 18, pdf: 12.5 },
      { header: 'Propietario', kind: 'text', get: (g) => (g.origin === 'CLIENTE' ? `Cliente: ${g.customer?.full_name ?? ''}` : 'Empresa'), width: 22 },
      { header: 'Estado', kind: 'status', get: (g) => PIECE_STATUS_LABELS[g.status], width: 14, pdf: 11 },
      { header: 'Ubicación', kind: 'text', get: (g) => [g.product ? `En ${g.product.code}` : null, g.order?.number].filter(Boolean).join(' · '), width: 18, pdf: 15.5 },
      { header: 'Cant.', kind: 'int', get: (g) => g.quantity, width: 7, pdf: 6.5, total: 'sum' },
      { header: 'Moneda', kind: 'text', get: (g) => g.currency, width: 8 },
      { header: 'Precio sin IGV', kind: 'money', get: (g) => g.price, width: 15, pdf: 13 },
      { header: 'Precio con IGV', kind: 'money', get: gross, width: 15, pdf: 13 },
      { header: 'Valor sin IGV', kind: 'money', get: (g) => n(g.price) * n(g.quantity), width: 16, pdf: 14, total: 'money' },
      { header: 'Valor con IGV', kind: 'money', get: value, width: 16, pdf: 14, total: 'money' },
    ];
    if (withCost) cols.push({ header: 'Costo unit.', kind: 'money', get: (g) => g.cost || null, width: 14, pdf: 13 });
    const carats = (g: Gem) => n(g.carat) * Math.max(n(g.quantity), 1);
    return {
      title: 'Vitrina · Piedras y diamantes',
      fileName: `vitrina-piedras-${fileStamp()}`,
      filters,
      rows,
      cols,
      currency: (g) => g.currency,
      status: (g) => g.status,
      kpis: [
        { label: 'Piedras · con certificado', value: `${intFmt.format(rows.length)} · ${intFmt.format(rows.filter((g) => g.certificate_number).length)} cert.` },
        { label: 'Quilates en total', value: `${caratFmt.format(rows.reduce((a, g) => a + carats(g), 0))} ct` },
        { label: 'Valor de venta sin IGV', value: byCurrency(rows, (g) => g.currency, (g) => n(g.price) * n(g.quantity)) },
        { label: 'Valor de venta con IGV', value: byCurrency(rows, (g) => g.currency, value) },
      ],
      group: { header: 'Tipo de piedra', key: (g) => GEM_TYPE_LABELS[g.gem_type], units: (g) => n(g.quantity), carats, value },
    };
  }

  // ------------------------------------------------------------ API

  async products(format: 'excel' | 'pdf', rows: Product[], filters: string, withCost: boolean): Promise<void> {
    const rate = await this.rate();
    const sheet = this.productSheet(rows, this.withTax(filters, rate), withCost, rate);
    return format === 'excel' ? this.excel(sheet) : this.pdf(sheet);
  }

  async gems(format: 'excel' | 'pdf', rows: Gem[], filters: string, withCost: boolean): Promise<void> {
    const rate = await this.rate();
    const sheet = this.gemSheet(rows, this.withTax(filters, rate), withCost, rate);
    return format === 'excel' ? this.excel(sheet) : this.pdf(sheet);
  }

  private async rate(): Promise<number> {
    await this.lookups.ensureLoaded();
    return this.lookups.taxRate();
  }

  private withTax(filters: string, rate: number): string {
    return `${filters}   ·   Precios con IGV (${rate}%)`;
  }

  // ------------------------------------------------------------ Excel

  private async excel<T>(sheet: Sheet<T>): Promise<void> {
    const s: Sheet<T> = { ...sheet, cols: sheet.cols.filter((c) => c.excel !== false) };
    await this.lookups.ensureLoaded();
    const settings = this.lookups.settings();
    const company = settings?.company_name ?? 'Orfebrería';
    const [{ default: ExcelJS }, logo] = await Promise.all([import('exceljs'), this.logo(settings?.logo ?? null)]);
    const wb = new ExcelJS.Workbook();
    wb.creator = company;
    wb.created = new Date();

    const ws = wb.addWorksheet(s.group.header === 'Categoría' ? 'Joyas' : 'Piedras', {
      views: [{ state: 'frozen', ySplit: 8, showGridLines: false }],
      pageSetup: { paperSize: 9, orientation: 'landscape', fitToPage: true, fitToWidth: 1, fitToHeight: 0, margins: { left: 0.4, right: 0.4, top: 0.5, bottom: 0.6, header: 0.3, footer: 0.3 } },
      headerFooter: { oddFooter: `&L&8${company} · ${s.title}&R&8Página &P de &N` },
    });
    const last = s.cols.length;
    s.cols.forEach((c, i) => (ws.getColumn(i + 1).width = c.width));

    // Encabezado: logo a la izquierda; el texto empieza en la primera columna libre a su derecha.
    let first = 1;
    if (logo) {
      const h = 58;
      const w = Math.min(h * logo.ratio, 180);
      ws.addImage(wb.addImage({ base64: logo.data, extension: logo.format === 'PNG' ? 'png' : 'jpeg' }), { tl: { col: 0.1, row: 0.15 }, ext: { width: w, height: h } });
      let px = 0;
      while (first <= last - 2 && px < w + 10) px += s.cols[first++ - 1].width * 7.2;
    }
    const line = (row: number, text: string, font: Partial<import('exceljs').Font>, height?: number) => {
      ws.mergeCells(row, first, row, last);
      const cell = ws.getCell(row, first);
      cell.value = text;
      cell.font = { name: 'Calibri', ...font };
      cell.alignment = { vertical: 'middle' };
      if (height) ws.getRow(row).height = height;
    };
    line(1, company, { bold: true, size: 16, color: { argb: hex(INK) } }, 24);
    line(2, s.title.toUpperCase(), { bold: true, size: 11, color: { argb: hex(GOLD) } }, 18);
    line(3, `${s.filters}   ·   Generado: ${stamp()}`, { italic: true, size: 9, color: { argb: hex(MUTED) } }, 16);
    for (let c = 1; c <= last; c++) ws.getCell(4, c).border = { bottom: { style: 'medium', color: { argb: hex(GOLD) } } };
    ws.getRow(4).height = 6;

    // Franja de indicadores (filas 5–6): cada uno ocupa un tramo de columnas.
    ws.getRow(5).height = 16;
    ws.getRow(6).height = 24;
    const spans = this.spans(last, s.kpis.length);
    s.kpis.forEach((k, i) => {
      const [a, b] = spans[i];
      ws.mergeCells(5, a, 5, b);
      ws.mergeCells(6, a, 6, b);
      const label = ws.getCell(5, a);
      const value = ws.getCell(6, a);
      label.value = k.label.toUpperCase();
      label.font = { size: 8, bold: true, color: { argb: hex(MUTED) } };
      value.value = k.value;
      value.font = { size: 13, bold: true, color: { argb: hex(INK) } };
      for (const cell of [label, value]) {
        cell.fill = { type: 'pattern', pattern: 'solid', fgColor: { argb: hex(TILE) } };
        cell.alignment = { vertical: 'middle', indent: 1 };
        cell.border = { left: { style: 'thick', color: { argb: hex(GOLD) } }, right: { style: 'medium', color: { argb: 'FFFFFFFF' } } };
      }
    });

    // Tabla
    const HEAD = 8;
    const head = ws.getRow(HEAD);
    head.height = 22;
    s.cols.forEach((c, i) => {
      const cell = head.getCell(i + 1);
      cell.value = c.header;
      cell.font = { bold: true, size: 10, color: { argb: 'FFFFFFFF' } };
      cell.fill = { type: 'pattern', pattern: 'solid', fgColor: { argb: hex(INK) } };
      cell.alignment = { vertical: 'middle', horizontal: this.numeric(c) ? 'right' : 'left', indent: this.numeric(c) ? 0 : 0.5 };
    });

    const thin = { style: 'thin' as const, color: { argb: 'FFE3E1DA' } };
    s.rows.forEach((r, ri) => {
      const row = ws.getRow(HEAD + 1 + ri);
      row.height = 18;
      const cur = s.currency(r);
      s.cols.forEach((c, i) => {
        const cell = row.getCell(i + 1);
        const v = c.get(r);
        cell.value = v === null || v === undefined || v === '' ? null : this.numeric(c) || c.kind === 'pct' ? Number(v) : String(v);
        cell.alignment = { vertical: 'middle', horizontal: this.numeric(c) || c.kind === 'pct' ? 'right' : 'left', indent: this.numeric(c) ? 0 : 0.5, wrapText: c.header === 'Piedras' };
        cell.border = { bottom: thin };
        cell.font = { size: 10, color: { argb: hex(INK) } };
        if (ri % 2) cell.fill = { type: 'pattern', pattern: 'solid', fgColor: { argb: hex(ZEBRA) } };
        if (c.kind === 'money') cell.numFmt = XL_MONEY[cur];
        else if (c.kind === 'qty') cell.numFmt = '#,##0.00';
        else if (c.kind === 'carat') cell.numFmt = '#,##0.00#';
        else if (c.kind === 'int') cell.numFmt = '#,##0';
        else if (c.kind === 'pct') cell.numFmt = '0.0%';
        else if (c.kind === 'status') {
          const st = STATUS_STYLE[s.status(r)];
          cell.fill = { type: 'pattern', pattern: 'solid', fgColor: { argb: hex(st.bg) } };
          cell.font = { size: 10, bold: true, color: { argb: hex(st.fg) } };
          cell.alignment = { vertical: 'middle', horizontal: 'center' };
        }
      });
    });

    const firstData = HEAD + 1;
    const lastData = HEAD + s.rows.length;
    if (s.rows.length) {
      ws.autoFilter = { from: { row: HEAD, column: 1 }, to: { row: lastData, column: last } };
      this.excelTotals(ws, s, firstData, lastData);
    }

    this.excelSummary(wb.addWorksheet('Resumen', { views: [{ showGridLines: false }] }), s, company);

    const buffer = await wb.xlsx.writeBuffer();
    this.save(new Blob([buffer], { type: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet' }), `${s.fileName}.xlsx`);
  }

  /** Totales con fórmulas (siguen valiendo si se filtra o edita la hoja): una fila por moneda presente. */
  private excelTotals<T>(ws: Worksheet, s: Sheet<T>, firstData: number, lastData: number): void {
    const curCol = s.cols.findIndex((c) => c.header === 'Moneda') + 1;
    const letter = (i: number) => ws.getColumn(i).letter;
    const currencies = (['PEN', 'USD'] as Currency[]).filter((c) => s.rows.some((r) => s.currency(r) === c));
    const labelSpan = Math.max(1, s.cols.findIndex((c) => c.total) );
    currencies.forEach((cur, k) => {
      const rowN = lastData + 2 + k;
      const row = ws.getRow(rowN);
      row.height = 20;
      ws.mergeCells(rowN, 1, rowN, labelSpan);
      const label = row.getCell(1);
      label.value = k === 0 ? 'Total' : '';
      label.alignment = { vertical: 'middle', horizontal: 'right', indent: 1 };
      s.cols.forEach((c, i) => {
        const col = i + 1;
        const range = `${letter(col)}${firstData}:${letter(col)}${lastData}`;
        const cell = row.getCell(col);
        if (c.total === 'money' && curCol) {
          const result = s.rows.filter((r) => s.currency(r) === cur).reduce((a, r) => a + n(c.get(r)), 0);
          cell.value = { formula: `SUMIF(${letter(curCol)}${firstData}:${letter(curCol)}${lastData},"${cur}",${range})`, result };
          cell.numFmt = XL_MONEY[cur];
        } else if (c.total === 'sum' && k === 0) {
          const result = s.rows.reduce((a, r) => a + n(c.get(r)), 0);
          cell.value = { formula: `SUBTOTAL(9,${range})`, result };
          cell.numFmt = c.kind === 'int' ? '#,##0' : c.kind === 'carat' ? '#,##0.00#' : '#,##0.00';
        }
      });
      for (let col = 1; col <= s.cols.length; col++) {
        const cell = row.getCell(col);
        cell.font = { bold: true, size: 10, color: { argb: hex(INK) } };
        cell.fill = { type: 'pattern', pattern: 'solid', fgColor: { argb: hex(TILE) } };
        cell.border = { top: { style: k === 0 ? 'medium' : 'thin', color: { argb: hex(GOLD) } } };
        if (col > labelSpan) cell.alignment = { vertical: 'middle', horizontal: 'right' };
      }
    });
  }

  /** Hoja "Resumen": agrupación por categoría o tipo, con unidades, quilates y valor por moneda. */
  private excelSummary<T>(ws: Worksheet, s: Sheet<T>, company: string): void {
    const rows = this.groups(s);
    const withCarats = !!s.group.carats;
    const headers = [s.group.header, 'Registros', 'Unidades', ...(withCarats ? ['Quilates'] : []), 'Valor S/ con IGV', 'Valor US$ con IGV'];
    headers.forEach((_, i) => (ws.getColumn(i + 1).width = i === 0 ? 26 : 15));
    ws.mergeCells(1, 1, 1, headers.length);
    ws.getCell(1, 1).value = company;
    ws.getCell(1, 1).font = { bold: true, size: 14, color: { argb: hex(INK) } };
    ws.mergeCells(2, 1, 2, headers.length);
    ws.getCell(2, 1).value = `RESUMEN POR ${s.group.header.toUpperCase()}`;
    ws.getCell(2, 1).font = { bold: true, size: 11, color: { argb: hex(GOLD) } };
    ws.mergeCells(3, 1, 3, headers.length);
    ws.getCell(3, 1).value = s.filters;
    ws.getCell(3, 1).font = { italic: true, size: 9, color: { argb: hex(MUTED) } };

    const head = ws.getRow(5);
    head.height = 20;
    headers.forEach((h, i) => {
      const cell = head.getCell(i + 1);
      cell.value = h;
      cell.font = { bold: true, color: { argb: 'FFFFFFFF' } };
      cell.fill = { type: 'pattern', pattern: 'solid', fgColor: { argb: hex(INK) } };
      cell.alignment = { vertical: 'middle', horizontal: i ? 'right' : 'left', indent: i ? 0 : 0.5 };
    });
    const put = (rowN: number, g: { name: string; count: number; units: number; carats: number; pen: number; usd: number }, total = false) => {
      const values = [g.name, g.count, g.units, ...(withCarats ? [g.carats] : []), g.pen, g.usd];
      const fmts = ['@', '#,##0', '#,##0', ...(withCarats ? ['#,##0.00#'] : []), XL_MONEY.PEN, XL_MONEY.USD];
      const row = ws.getRow(rowN);
      row.height = 18;
      values.forEach((v, i) => {
        const cell = row.getCell(i + 1);
        cell.value = v;
        cell.numFmt = fmts[i];
        cell.alignment = { vertical: 'middle', horizontal: i ? 'right' : 'left', indent: i ? 0 : 0.5 };
        cell.font = { bold: total, color: { argb: hex(INK) } };
        cell.border = total ? { top: { style: 'medium', color: { argb: hex(GOLD) } } } : { bottom: { style: 'thin', color: { argb: 'FFE3E1DA' } } };
        if (total) cell.fill = { type: 'pattern', pattern: 'solid', fgColor: { argb: hex(TILE) } };
        else if ((rowN - 6) % 2) cell.fill = { type: 'pattern', pattern: 'solid', fgColor: { argb: hex(ZEBRA) } };
      });
    };
    rows.forEach((g, i) => put(6 + i, g));
    put(6 + rows.length, rows.reduce((a, g) => ({ name: 'Total', count: a.count + g.count, units: a.units + g.units, carats: a.carats + g.carats, pen: a.pen + g.pen, usd: a.usd + g.usd }), { name: 'Total', count: 0, units: 0, carats: 0, pen: 0, usd: 0 }), true);
  }

  // ------------------------------------------------------------ PDF

  private async pdf<T>(s: Sheet<T>): Promise<void> {
    await this.lookups.ensureLoaded();
    const settings = this.lookups.settings();
    const company = settings?.company_name ?? 'Orfebrería';
    const { doc, autoTable, brand, width, height } = await createPdf(settings, 'a4', 'landscape');
    const M = 12;
    const cols = s.cols.filter((c) => c.pdf);

    // Encabezado (solo en la primera página): logo, empresa y título a la derecha, filete dorado.
    let x = M;
    if (brand.logo) {
      const h = 15;
      const w = Math.min(h * brand.logo.ratio, 48);
      doc.addImage(brand.logo.data, brand.logo.format, M, 8, w, w / brand.logo.ratio, undefined, 'FAST');
      x = M + w + 5;
    }
    doc.setTextColor(...INK);
    doc.setFont('helvetica', 'bold');
    doc.setFontSize(14);
    doc.text(company, x, 14);
    doc.setFont('helvetica', 'normal');
    doc.setFontSize(8);
    doc.setTextColor(...MUTED);
    doc.text([settings?.tax_id ? `RUC ${settings.tax_id}` : null, settings?.address, settings?.phone].filter(Boolean).join('  ·  '), x, 19.5);

    doc.setTextColor(...GOLD);
    doc.setFont('helvetica', 'bold');
    doc.setFontSize(13);
    doc.text(s.title.toUpperCase(), width - M, 14, { align: 'right' });
    doc.setFont('helvetica', 'normal');
    doc.setFontSize(8);
    doc.setTextColor(...MUTED);
    doc.text(`Generado: ${stamp()}`, width - M, 19.5, { align: 'right' });

    doc.setDrawColor(...GOLD);
    doc.setLineWidth(0.6);
    doc.line(M, 25, width - M, 25);
    doc.setFontSize(8.5);
    doc.text(doc.splitTextToSize(s.filters, width - M * 2)[0], M, 30.5);

    // Indicadores
    const gap = 4;
    const tileW = (width - M * 2 - gap * (s.kpis.length - 1)) / s.kpis.length;
    s.kpis.forEach((k, i) => {
      const tx = M + i * (tileW + gap);
      doc.setFillColor(...TILE);
      doc.roundedRect(tx, 34, tileW, 16, 1.5, 1.5, 'F');
      doc.setFillColor(...GOLD);
      doc.rect(tx, 34, 1.2, 16, 'F');
      doc.setFont('helvetica', 'bold');
      doc.setFontSize(7);
      doc.setTextColor(...MUTED);
      doc.text(k.label.toUpperCase(), tx + 4.5, 39.5);
      doc.setFontSize(11.5);
      doc.setTextColor(...INK);
      doc.text(doc.splitTextToSize(k.value, tileW - 7)[0], tx + 4.5, 46.5);
    });

    // Tabla: anchos proporcionales al peso de cada columna.
    const usable = width - M * 2;
    const weight = cols.reduce((a, c) => a + (c.pdf ?? 0), 0);
    const currencies = (['PEN', 'USD'] as Currency[]).filter((c) => s.rows.some((r) => s.currency(r) === c));
    // Totales: "Total" ocupa las columnas sin total; la primera fila lleva las cantidades y cada moneda su monto.
    const labelSpan = Math.max(1, cols.findIndex((c) => c.total));
    const foot = currencies.map((cur, k) => [
      { content: k === 0 ? 'Total' : '', colSpan: labelSpan, styles: { halign: 'right' as const } },
      ...cols.slice(labelSpan).map((c) => {
        if (c.total === 'money') return formatMoney(s.rows.filter((r) => s.currency(r) === cur).reduce((a, r) => a + n(c.get(r)), 0), cur);
        if (c.total === 'sum' && k === 0) return this.text(c, s.rows.reduce((a, r) => a + n(c.get(r)), 0), cur);
        return '';
      }),
    ]);
    const footer = () => {
      doc.setFont('helvetica', 'normal');
      doc.setFontSize(7.5);
      doc.setTextColor(...MUTED);
      doc.setDrawColor(225, 222, 214);
      doc.setLineWidth(0.2);
      doc.line(M, height - 10, width - M, height - 10);
      doc.text(`${company} · ${s.title}`, M, height - 6);
      doc.text(`Página ${doc.getCurrentPageInfo().pageNumber} de {total}`, width - M, height - 6, { align: 'right' });
    };

    autoTable(doc, {
      startY: 55,
      margin: { left: M, right: M, top: 14, bottom: 14 },
      head: [cols.map((c) => c.short ?? c.header)],
      body: s.rows.map((r) => cols.map((c) => this.text(c, c.get(r), s.currency(r)))),
      foot: s.rows.length ? foot : undefined,
      showFoot: 'lastPage',
      showHead: 'everyPage',
      rowPageBreak: 'avoid',
      theme: 'plain',
      // Con muchas columnas (piedras con costo, joyas con margen) la letra baja un poco para que nada se parta.
      styles: { font: 'helvetica', fontSize: cols.length > 14 ? 7 : 7.6, cellPadding: { top: 1.9, bottom: 1.9, left: 1.4, right: 1.4 }, textColor: INK, valign: 'middle', overflow: 'linebreak' },
      headStyles: { fillColor: INK, textColor: 255, fontStyle: 'bold', fontSize: cols.length > 14 ? 7 : 7.6 },
      footStyles: { fillColor: TILE, textColor: INK, fontStyle: 'bold' },
      alternateRowStyles: { fillColor: ZEBRA },
      columnStyles: Object.fromEntries(
        cols.map((c, i) => [i, { cellWidth: (usable * (c.pdf ?? 0)) / weight, halign: this.numeric(c) || c.kind === 'pct' ? 'right' : c.kind === 'status' ? 'center' : 'left' }]),
      ),
      didParseCell: (d) => {
        const c = cols[d.column.index];
        if (d.section === 'head') d.cell.styles.halign = this.numeric(c) || c.kind === 'pct' ? 'right' : c.kind === 'status' ? 'center' : 'left';
        // Totales del pie alineados como su columna.
        if (d.section === 'foot' && d.cell.colSpan === 1 && (this.numeric(c) || c.kind === 'pct')) d.cell.styles.halign = 'right';
        if (d.section === 'body' && c.kind === 'status') {
          const st = STATUS_STYLE[s.status(s.rows[d.row.index])];
          d.cell.styles.textColor = st.fg;
          d.cell.styles.fontStyle = 'bold';
        }
        if (d.section === 'body' && c.header === 'Código') d.cell.styles.textColor = MUTED;
      },
      willDrawCell: (d) => {
        // Línea fina bajo cada fila (más limpio que una rejilla completa).
        if (d.section === 'body') {
          doc.setDrawColor(232, 229, 221);
          doc.setLineWidth(0.15);
          doc.line(d.cell.x, d.cell.y + d.cell.height, d.cell.x + d.cell.width, d.cell.y + d.cell.height);
        }
      },
      didDrawPage: footer,
    });

    if (!s.rows.length) {
      doc.setFontSize(10);
      doc.setTextColor(...MUTED);
      doc.text('No hay registros con los filtros aplicados.', width / 2, 75, { align: 'center' });
    } else {
      // Resumen por categoría / tipo
      const groups = this.groups(s);
      const withCarats = !!s.group.carats;
      const lastY = (doc as unknown as { lastAutoTable: { finalY: number } }).lastAutoTable.finalY;
      const need = 16 + (groups.length + 2) * 7;
      let y = lastY + 10;
      if (y + need > height - 14) {
        doc.addPage();
        footer();
        y = 18;
      }
      doc.setFont('helvetica', 'bold');
      doc.setFontSize(9);
      doc.setTextColor(...GOLD);
      doc.text(`RESUMEN POR ${s.group.header.toUpperCase()}`, M, y);
      const total = groups.reduce((a, g) => ({ count: a.count + g.count, units: a.units + g.units, carats: a.carats + g.carats, pen: a.pen + g.pen, usd: a.usd + g.usd }), { count: 0, units: 0, carats: 0, pen: 0, usd: 0 });
      const line = (g: typeof total & { name: string }) => [
        g.name,
        intFmt.format(g.count),
        intFmt.format(g.units),
        ...(withCarats ? [`${caratFmt.format(g.carats)} ct`] : []),
        g.pen ? formatMoney(g.pen) : '—',
        g.usd ? formatMoney(g.usd, 'USD') : '—',
      ];
      autoTable(doc, {
        startY: y + 3,
        margin: { left: M, right: M, bottom: 14 },
        tableWidth: withCarats ? 170 : 150,
        head: [[s.group.header, 'Registros', 'Unidades', ...(withCarats ? ['Quilates'] : []), 'Valor S/ con IGV', 'Valor US$ con IGV']],
        body: groups.map(line),
        foot: [line({ ...total, name: 'Total' })],
        theme: 'plain',
        styles: { fontSize: 7.6, cellPadding: 1.8, textColor: INK },
        headStyles: { fillColor: INK, textColor: 255, fontStyle: 'bold' },
        footStyles: { fillColor: TILE, textColor: INK, fontStyle: 'bold' },
        alternateRowStyles: { fillColor: ZEBRA },
        columnStyles: { 0: { halign: 'left' } },
        didParseCell: (d) => {
          if (d.column.index > 0) d.cell.styles.halign = 'right';
        },
        didDrawPage: footer,
      });
    }

    doc.putTotalPages('{total}');
    doc.save(`${s.fileName}.pdf`);
  }

  // ------------------------------------------------------------ utilidades

  private groups<T>(s: Sheet<T>): { name: string; count: number; units: number; carats: number; pen: number; usd: number }[] {
    const map = new Map<string, { name: string; count: number; units: number; carats: number; pen: number; usd: number }>();
    for (const r of s.rows) {
      const name = s.group.key(r);
      const g = map.get(name) ?? { name, count: 0, units: 0, carats: 0, pen: 0, usd: 0 };
      g.count++;
      g.units += s.group.units(r);
      g.carats += s.group.carats?.(r) ?? 0;
      if (s.currency(r) === 'USD') g.usd += s.group.value(r);
      else g.pen += s.group.value(r);
      map.set(name, g);
    }
    for (const g of map.values()) Object.assign(g, { carats: Math.round(g.carats * 1000) / 1000, pen: round2(g.pen), usd: round2(g.usd) });
    return [...map.values()].sort((a, b) => b.pen + b.usd - (a.pen + a.usd) || b.count - a.count);
  }

  private text<T>(c: Col<T>, v: unknown, cur: Currency): string {
    if (v === null || v === undefined || v === '') return '—';
    switch (c.kind) {
      case 'money':
        return formatMoney(Number(v), cur);
      case 'qty':
        return qtyFmt.format(Number(v));
      case 'carat':
        return caratFmt.format(Number(v));
      case 'int':
        return intFmt.format(Number(v));
      case 'pct':
        return `${(Number(v) * 100).toFixed(1)}%`;
      default:
        return String(v);
    }
  }

  private numeric<T>(c: Col<T>): boolean {
    return c.kind === 'money' || c.kind === 'qty' || c.kind === 'carat' || c.kind === 'int';
  }

  /** Reparte `total` columnas en `parts` tramos contiguos lo más parejos posible. */
  private spans(total: number, parts: number): [number, number][] {
    const out: [number, number][] = [];
    let start = 1;
    for (let i = 0; i < parts; i++) {
      const size = Math.floor(total / parts) + (i < total % parts ? 1 : 0);
      out.push([start, start + size - 1]);
      start += size;
    }
    return out;
  }

  private async logo(dataUrl: string | null) {
    const { loadLogo } = await import('../../../shared/pdf/pdf-kit');
    return loadLogo(dataUrl);
  }

  private save(blob: Blob, name: string): void {
    const url = URL.createObjectURL(blob);
    const a = document.createElement('a');
    a.href = url;
    a.download = name;
    a.click();
    setTimeout(() => URL.revokeObjectURL(url), 1000);
  }
}
