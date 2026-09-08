import { LightningElement, wire } from 'lwc';
import { refreshApex } from '@salesforce/apex';
import getTransactions from '@salesforce/apex/PayForceTransactionController.getTransactions';
import getTransactionKpis from '@salesforce/apex/PayForceTransactionController.getTransactionKpis';
import captureAuthorizedPayment from '@salesforce/apex/PayForceTransactionController.captureAuthorizedPayment';

const PAGE_SIZE = 25;
const SEARCH_DEBOUNCE_MS = 350;

const STATUS_TONE = {
    Captured: 'pf-ok',
    Authorized: 'pf-info',
    Pending: 'pf-warn',
    Failed: 'pf-danger',
    Refunded: 'pf-warn',
    'Partially Refunded': 'pf-warn',
    Disputed: 'pf-danger',
    Voided: 'pf-danger'
};

export default class PayforceTransactions extends LightningElement {
    searchTerm = '';
    status = '';
    methodType = '';
    pageNumber = 1;

    page;
    kpis;
    error;
    busyId;
    loaded = false;

    _wiredPage;
    _debounce;

    @wire(getTransactions, {
        searchTerm: '$searchTerm',
        status: '$status',
        methodType: '$methodType',
        pageNumber: '$pageNumber',
        pageSize: PAGE_SIZE
    })
    wiredTransactions(result) {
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

    @wire(getTransactionKpis)
    wiredKpis({ data, error }) {
        if (data) {
            this.kpis = data;
        } else if (error) {
            this.error = this.readError(error);
        }
    }

    // ------------------------------------------------------------------ options

    get statusOptions() {
        return [
            { value: '', label: 'All statuses' },
            { value: 'Pending', label: 'Pending' },
            { value: 'Authorized', label: 'Authorized' },
            { value: 'Captured', label: 'Captured' },
            { value: 'Failed', label: 'Failed' },
            { value: 'Refunded', label: 'Refunded' },
            { value: 'Partially Refunded', label: 'Partially Refunded' },
            { value: 'Disputed', label: 'Disputed' },
            { value: 'Voided', label: 'Voided' }
        ];
    }

    get methodOptions() {
        return [
            { value: '', label: 'All methods' },
            { value: 'Credit Card', label: 'Credit Card' },
            { value: 'Debit Card', label: 'Debit Card' },
            { value: 'ACH', label: 'ACH' },
            { value: 'Apple Pay', label: 'Apple Pay' },
            { value: 'Google Pay', label: 'Google Pay' },
            { value: 'PayPal', label: 'PayPal' },
            { value: 'Bank Transfer', label: 'Bank Transfer' }
        ];
    }

    // ------------------------------------------------------------------ derived

    get isLoading() {
        return !this.loaded;
    }

    get kpiTiles() {
        const k = this.kpis;
        if (!k) {
            return [];
        }
        return [
            { key: 'cap', label: 'Captured', value: this.money(k.capturedAmount), foot: `${k.capturedCount} payments` },
            {
                key: 'auth',
                label: 'Authorized',
                value: this.money(k.authorizedAmount),
                foot: `${k.authorizedCount} awaiting capture`
            },
            { key: 'fail', label: 'Failed', value: this.money(k.failedAmount), foot: `${k.failedCount} attempts` },
            { key: 'ref', label: 'Refunded', value: this.money(k.refundedAmount), foot: `${k.refundedCount} payments` }
        ];
    }

    get rows() {
        const records = this.page?.records || [];
        return records.map((r) => ({
            ...r,
            amountText: this.money(r.amount, r.currencyCode),
            tone: `pf-badge ${STATUS_TONE[r.status] || ''}`,
            createdText: this.dateTime(r.createdDate),
            tokenShort: r.transactionToken ? `${r.transactionToken.slice(0, 14)}…` : '—',
            canCapture: r.status === 'Authorized',
            capturing: this.busyId === r.id
        }));
    }

    get hasRows() {
        return this.rows.length > 0;
    }

    get rangeText() {
        const p = this.page;
        if (!p || !p.totalCount) {
            return 'No transactions';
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

    handleSearch(event) {
        const value = event.target.value;
        window.clearTimeout(this._debounce);
        this._debounce = window.setTimeout(() => {
            this.pageNumber = 1;
            this.searchTerm = value;
        }, SEARCH_DEBOUNCE_MS);
    }

    handleStatus(event) {
        this.pageNumber = 1;
        this.status = event.target.value;
    }

    handleMethod(event) {
        this.pageNumber = 1;
        this.methodType = event.target.value;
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

    async handleCapture(event) {
        const paymentId = event.target.dataset.id;
        this.busyId = paymentId;
        this.error = undefined;
        try {
            await captureAuthorizedPayment({ paymentId });
            await refreshApex(this._wiredPage);
        } catch (e) {
            this.error = this.readError(e);
        } finally {
            this.busyId = undefined;
        }
    }

    disconnectedCallback() {
        window.clearTimeout(this._debounce);
    }

    // ------------------------------------------------------------------ formatting

    money(value, currencyCode) {
        if (value === null || value === undefined) {
            return '—';
        }
        return new Intl.NumberFormat(undefined, {
            style: 'currency',
            currency: currencyCode || 'USD',
            maximumFractionDigits: 2
        }).format(Number(value));
    }

    dateTime(iso) {
        if (!iso) {
            return '—';
        }
        return new Date(iso).toLocaleString(undefined, {
            day: 'numeric',
            month: 'short',
            hour: '2-digit',
            minute: '2-digit'
        });
    }

    readError(error) {
        return (
            error?.body?.message ||
            error?.body?.pageErrors?.[0]?.message ||
            error?.message ||
            'Something went wrong loading transactions.'
        );
    }
}