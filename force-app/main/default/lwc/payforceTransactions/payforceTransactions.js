import { LightningElement, wire } from 'lwc';
import { refreshApex } from '@salesforce/apex';
import getTransactions from '@salesforce/apex/PayForceTransactionController.getTransactions';
import getTransactionKpis from '@salesforce/apex/PayForceTransactionController.getTransactionKpis';
import getTransactionDetail from '@salesforce/apex/PayForceTransactionController.getTransactionDetail';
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

/** Rendered wherever a value is simply not known - blank reads as a loading glitch, this does not. */
const EMPTY_VALUE = '—';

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
            tokenShort: r.transactionToken ? `${r.transactionToken.slice(0, 14)}…` : EMPTY_VALUE,
            canCapture: r.status === 'Authorized',
            capturing: this.busyId === r.id,
            payerDisplay: r.payerName || EMPTY_VALUE,
            linkCreatedByDisplay: r.linkCreatedByName || EMPTY_VALUE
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

    // ------------------------------------------------------------------ list handlers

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

    /**
     * event.stopPropagation() is not decoration: this button lives inside a row that is itself
     * clickable (see handleRowClick), and without this a capture click would also open the detail
     * panel on top of whatever the capture click just did.
     */
    async handleCapture(event) {
        event.stopPropagation();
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

    // ------------------------------------------------------------------ the detail panel
    //
    // The modal itself is c/payforceTransactionDetail, shared with payforceMyPayments so the
    // merchant console and the payer's own portal show one transaction the same way - see that
    // component for the native <dialog> top-layer explanation and the shaping of a raw
    // TransactionDetail into display-ready text. This page's job is only to fetch the data
    // (getTransactionDetail) and hand it to the shared component's raw-detail/loading/error
    // properties; opening it is one imperative call through a template reference.

    selectedPaymentId;
    detailData;
    detailLoading = false;
    detailError;

    /**
     * Opens the panel immediately, on whatever the row already told the table - the amount, the
     * status, the payment number - so there is something on screen the instant an operator clicks,
     * rather than a blank dialog while the network round trip is outstanding. getTransactionDetail
     * then fills in everything the row could not show.
     */
    async handleRowClick(event) {
        const paymentId = event.currentTarget.dataset.id;
        await this.openDetail(paymentId);
    }

    /** Enter or Space activates the row exactly as a click would - the role="button" contract. */
    handleRowKeydown(event) {
        if (event.key !== 'Enter' && event.key !== ' ') {
            return;
        }
        event.preventDefault();
        const paymentId = event.currentTarget.dataset.id;
        this.openDetail(paymentId);
    }

    /**
     * The explicit View button does exactly what clicking the row does. stopPropagation because
     * the button sits inside the same clickable row - see handleCapture just above for the same
     * reasoning applied to Capture.
     */
    handleViewClick(event) {
        event.stopPropagation();
        const paymentId = event.currentTarget.dataset.id;
        this.openDetail(paymentId);
    }

    async openDetail(paymentId) {
        this.selectedPaymentId = paymentId;
        this.detailData = undefined;
        this.detailError = undefined;
        this.detailLoading = true;
        const dialog = this.template.querySelector('c-payforce-transaction-detail');
        if (dialog) {
            dialog.openDialog();
        }

        try {
            const data = await getTransactionDetail({ paymentId });
            // A second click landing before the first round trip finished must not let a stale
            // response overwrite whichever row the operator is looking at now.
            if (this.selectedPaymentId !== paymentId) {
                return;
            }
            this.detailData = data;
        } catch (e) {
            if (this.selectedPaymentId === paymentId) {
                this.detailError = this.readError(e);
            }
        } finally {
            if (this.selectedPaymentId === paymentId) {
                this.detailLoading = false;
            }
        }
    }

    handleDetailClosed() {
        this.selectedPaymentId = undefined;
        this.detailData = undefined;
        this.detailError = undefined;
        this.detailLoading = false;
    }

    // ------------------------------------------------------------------ formatting

    money(value, currencyCode) {
        if (value === null || value === undefined) {
            return EMPTY_VALUE;
        }
        return new Intl.NumberFormat(undefined, {
            style: 'currency',
            currency: currencyCode || 'USD',
            maximumFractionDigits: 2
        }).format(Number(value));
    }

    dateTime(iso) {
        if (!iso) {
            return EMPTY_VALUE;
        }
        return new Date(iso).toLocaleString(undefined, {
            day: 'numeric',
            month: 'short',
            year: 'numeric',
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