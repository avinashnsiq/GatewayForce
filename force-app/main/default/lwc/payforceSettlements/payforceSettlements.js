import { LightningElement, wire } from 'lwc';
import { refreshApex } from '@salesforce/apex';
import getSettlements from '@salesforce/apex/PayForceSettlementController.getSettlements';
import getSettlementTrend from '@salesforce/apex/PayForceSettlementController.getSettlementTrend';
import reconcileBatch from '@salesforce/apex/PayForceSettlementController.reconcileBatch';

const PAGE_SIZE = 25;
const TREND_DAYS = 14;

const CHART_W = 660;
const CHART_H = 190;
const PAD_B = 22;
const PAD_T = 10;

const STATUS_TONE = {
    Reconciled: 'pf-ok',
    Pending: 'pf-warn',
    Mismatch: 'pf-danger'
};

export default class PayforceSettlements extends LightningElement {
    status = '';
    pageNumber = 1;

    page;
    trend = [];
    error;
    notice;
    busyId;
    loaded = false;

    _wiredPage;

    @wire(getSettlements, { status: '$status', pageNumber: '$pageNumber', pageSize: PAGE_SIZE })
    wiredSettlements(result) {
        this._wiredPage = result;
        const { data, error } = result;
        if (data) {
            this.page = data;
            this.error = undefined;
            this.loaded = true;
        } else if (error) {
            this.error = this.readError(error);
            this.loaded = true;
        }
    }

    @wire(getSettlementTrend, { days: TREND_DAYS })
    wiredTrend({ data, error }) {
        if (data) {
            this.trend = data;
        } else if (error) {
            this.error = this.readError(error);
        }
    }

    get statusOptions() {
        return [
            { value: '', label: 'All statuses' },
            { value: 'Pending', label: 'Pending' },
            { value: 'Reconciled', label: 'Reconciled' },
            { value: 'Mismatch', label: 'Mismatch' }
        ];
    }

    get isLoading() {
        return !this.loaded;
    }

    get rows() {
        const records = this.page?.records || [];
        return records.map((r) => {
            const variance = Number(r.variance) || 0;
            return {
                ...r,
                expectedText: this.money(r.expectedAmount),
                depositedText: this.money(r.depositedAmount),
                varianceText: this.money(r.variance),
                varianceClass: variance === 0 ? 'pf-num' : 'pf-num pf-variance-off',
                tone: `pf-badge ${STATUS_TONE[r.status] || ''}`,
                batchText: this.dateOnly(r.batchDate),
                busy: this.busyId === r.id
            };
        });
    }

    get hasRows() {
        return this.rows.length > 0;
    }

    get mismatchCount() {
        return this.rows.filter((r) => r.status === 'Mismatch').length;
    }

    /** Expected against deposited, drawn as paired bars. Plain SVG, no charting library. */
    get chart() {
        const points = this.trend || [];
        if (!points.length) {
            return null;
        }
        const peak = points.reduce(
            (m, p) => Math.max(m, Number(p.expectedAmount) || 0, Number(p.depositedAmount) || 0),
            0
        );
        const usableH = CHART_H - PAD_B - PAD_T;
        const slot = CHART_W / points.length;
        const barW = Math.max(3, slot * 0.3);

        const groups = points.map((p, i) => {
            const exp = Number(p.expectedAmount) || 0;
            const dep = Number(p.depositedAmount) || 0;
            const hE = peak > 0 ? Math.max(1, (exp / peak) * usableH) : 1;
            const hD = peak > 0 ? Math.max(1, (dep / peak) * usableH) : 1;
            const base = i * slot + slot / 2;
            return {
                key: p.isoDate || `d${i}`,
                expX: base - barW - 1,
                expY: CHART_H - PAD_B - hE,
                expH: hE,
                depX: base + 1,
                depY: CHART_H - PAD_B - hD,
                depH: hD,
                width: barW,
                label: p.dayLabel,
                labelX: base,
                showLabel: points.length <= 16 || i % 2 === 0,
                expTitle: `${p.dayLabel} expected ${this.money(exp)}`,
                depTitle: `${p.dayLabel} deposited ${this.money(dep)}`
            };
        });

        return {
            viewBox: `0 0 ${CHART_W} ${CHART_H}`,
            groups,
            axisY: CHART_H - PAD_B,
            axisX2: CHART_W,
            labelY: CHART_H - 7
        };
    }

    get hasChart() {
        return this.chart !== null;
    }

    get rangeText() {
        const p = this.page;
        if (!p || !p.totalCount) {
            return 'No settlement batches';
        }
        const from = (p.pageNumber - 1) * p.pageSize + 1;
        const to = Math.min(p.pageNumber * p.pageSize, p.totalCount);
        return `${from}–${to} of ${p.totalCount}`;
    }

    get noPrevious() {
        return !this.page?.hasPrevious;
    }

    get noNext() {
        return !this.page?.hasNext;
    }

    // ------------------------------------------------------------------ handlers

    handleStatus(event) {
        this.pageNumber = 1;
        this.status = event.target.value;
    }

    handlePrevious() {
        if (this.page?.hasPrevious) {
            this.pageNumber = this.page.pageNumber - 1;
        }
    }

    handleNext() {
        if (this.page?.hasNext) {
            this.pageNumber = this.page.pageNumber + 1;
        }
    }

    async handleReconcile(event) {
        const batchId = event.target.dataset.id;
        this.busyId = batchId;
        this.error = undefined;
        this.notice = undefined;
        try {
            const row = await reconcileBatch({ batchId });
            this.notice = `Batch ${row.name} is now ${row.status}.`;
            await refreshApex(this._wiredPage);
        } catch (e) {
            this.error = this.readError(e);
        } finally {
            this.busyId = undefined;
        }
    }

    // ------------------------------------------------------------------ formatting

    money(value) {
        if (value === null || value === undefined) {
            return '—';
        }
        return new Intl.NumberFormat(undefined, {
            style: 'currency',
            currency: 'USD',
            maximumFractionDigits: 2
        }).format(Number(value));
    }

    dateOnly(iso) {
        if (!iso) {
            return '—';
        }
        return new Date(iso).toLocaleDateString(undefined, { day: 'numeric', month: 'short', year: 'numeric' });
    }

    readError(error) {
        return (
            error?.body?.message ||
            error?.body?.pageErrors?.[0]?.message ||
            error?.message ||
            'Something went wrong loading settlements.'
        );
    }
}