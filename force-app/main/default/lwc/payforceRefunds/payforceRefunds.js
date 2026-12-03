import { LightningElement, wire } from 'lwc';
import { refreshApex } from '@salesforce/apex';
import getRefunds from '@salesforce/apex/PayForceRefundController.getRefunds';
import approveRefund from '@salesforce/apex/PayForceRefundController.approveRefund';
import denyRefund from '@salesforce/apex/PayForceRefundController.denyRefund';
import processRefund from '@salesforce/apex/PayForceRefundController.processRefund';

const PAGE_SIZE = 25;
const SEARCH_DEBOUNCE_MS = 350;

const STATUS_TONE = {
    Submitted: 'pf-warn',
    Approved: 'pf-info',
    Processed: 'pf-ok',
    Denied: 'pf-danger'
};

export default class PayforceRefunds extends LightningElement {
    searchTerm = '';
    status = '';
    pageNumber = 1;

    page;
    error;
    notice;
    busyId;
    loaded = false;

    _wiredPage;
    _debounce;

    @wire(getRefunds, {
        searchTerm: '$searchTerm',
        status: '$status',
        pageNumber: '$pageNumber',
        pageSize: PAGE_SIZE
    })
    wiredRefunds(result) {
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

    get statusOptions() {
        return [
            { value: '', label: 'All statuses' },
            { value: 'Submitted', label: 'Submitted' },
            { value: 'Approved', label: 'Approved' },
            { value: 'Processed', label: 'Processed' },
            { value: 'Denied', label: 'Denied' }
        ];
    }

    get isLoading() {
        return !this.loaded;
    }

    get rows() {
        const records = this.page?.records || [];
        return records.map((r) => ({
            ...r,
            refundText: this.money(r.refundAmount),
            originalText: this.money(r.originalAmount),
            tone: `pf-badge ${STATUS_TONE[r.status] || ''}`,
            requestedText: this.dateOnly(r.requestedDate),
            canApprove: r.status === 'Submitted',
            canProcess: r.status === 'Approved',
            busy: this.busyId === r.id,
            approvalText: r.approvalRequired ? 'Manager approval' : 'Within threshold'
        }));
    }

    get hasRows() {
        return this.rows.length > 0;
    }

    get pendingCount() {
        return this.rows.filter((r) => r.status === 'Submitted').length;
    }

    get rangeText() {
        const p = this.page;
        if (!p || !p.totalCount) {
            return 'No refunds';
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

    handleApprove(event) {
        this.run(event.target.dataset.id, approveRefund, 'Refund approved.');
    }

    handleDeny(event) {
        const refundId = event.target.dataset.id;
        this.run(refundId, (args) => denyRefund({ ...args, reason: 'Denied from the Refunds console.' }), 'Refund denied.');
    }

    handleProcess(event) {
        this.run(event.target.dataset.id, processRefund, 'Refund sent for processing.');
    }

    async run(refundId, action, successMessage) {
        this.busyId = refundId;
        this.error = undefined;
        window.clearTimeout(this._noticeTimer);
        this.notice = undefined;
        try {
            await action({ refundId });
            this.notice = successMessage;
            this._noticeTimer = window.setTimeout(() => {
                this.notice = undefined;
            }, 5000);
            await refreshApex(this._wiredPage);
        } catch (e) {
            this.error = this.readError(e);
        } finally {
            this.busyId = undefined;
        }
    }

    handleDismissNotice() {
        window.clearTimeout(this._noticeTimer);
        this.notice = undefined;
    }

    disconnectedCallback() {
        window.clearTimeout(this._debounce);
        window.clearTimeout(this._noticeTimer);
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
            'Something went wrong loading refunds.'
        );
    }
}