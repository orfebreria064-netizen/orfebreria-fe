import { Injectable, inject } from '@angular/core';
import { SupabaseService } from '../../../core/services/supabase.service';
import { OrderStatus } from '../../../core/models/domain';
import { unwrap } from '../../../shared/utils/db';

export interface DashboardData {
  /** Periodo efectivo (ISO) y el anterior de igual duración, para comparar. */
  period: { from: string; to: string; prev_from: string; prev_to: string; granularity: 'week' | 'month' };
  kpis: {
    active_orders: number;
    in_production: number;
    ready_to_deliver: number;
    pending_quotations: number;
    /** Montos del periodo en soles; los de pedidos en dólares van en *_usd. */
    sales_period: number;
    sales_period_usd: number;
    sales_prev: number;
    collected_period: number;
    collected_period_usd: number;
    collected_prev: number;
    orders_period: number;
    receivable: number;
    receivable_usd: number;
    overdue_orders: number;
  };
  /** Pedidos creados en el periodo. */
  orders_by_status: { status: OrderStatus; count: number }[];
  /** Un punto por semana o por mes; from/to recortados al periodo. */
  sales_trend: { from: string; to: string; sales: number; collected: number }[];
  orders_by_service: { service: string; count: number }[];
  production_by_stage: { stage: string; position: number; count: number }[];
  upcoming_deliveries: {
    id: string;
    number: string;
    customer_name: string;
    title: string;
    due_date: string;
    status: OrderStatus;
    balance: number;
    currency: string;
  }[];
  alerts: {
    overdue: { id: string; number: string; customer_name: string; due_date: string }[];
    pending_quotations: { id: string; number: string; customer_name: string; expiry_date: string; total: number; currency: string }[];
    pending_payments: { id: string; number: string; customer_name: string; balance: number; currency: string }[];
    upcoming: { id: string; number: string; customer_name: string; due_date: string }[];
  };
}

/** Dashboard gerencial: una sola llamada RPC (get_dashboard), filtrada por RLS. */
@Injectable({ providedIn: 'root' })
export class DashboardService {
  private readonly db = inject(SupabaseService).client;

  /** from/to en ISO (yyyy-mm-dd), ambos incluidos. */
  async load(from: string, to: string): Promise<DashboardData> {
    await this.db.rpc('expire_quotations');
    return unwrap(await this.db.rpc('get_dashboard', { p_from: from, p_to: to })) as DashboardData;
  }
}
