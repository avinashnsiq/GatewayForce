import { LightningElement, api } from 'lwc';

/**
 * payforceTransactionDetail
 * ==========================
 * The transaction detail modal, as ONE component shared by the merchant console
 * (payforceTransactions) and the payer's own portal (payforceMyPayments).
 *
 * WHY A SHARED COMPONENT RATHER THAN TWO COPIES
 *   Before this existed, the merchant console and the payer's portal each grew their own detail
 *   view - the console's read the full picture from an admin-only Apex method, the portal's was a
 *   smaller panel built from whatever the row already had in memory. Two views of the same payment
 *   drift the moment either one is styled or extended and the other is not. This component is
 *   rendered by both; the shaping of a raw Apex result into display-ready text happens exactly once,
 *   here, rather than twice.
 *
 * WHAT THIS COMPONENT DOES NOT DO
 *   It never calls Apex itself. Each parent fetches its own detail - the console via
 *   PayForceTransactionController.getTransactionDetail, the portal via
 *   PayForceMyPaymentsController.getPaymentDetail, which is scoped to payments that caller owns -
 *   and hands the raw result to `rawDetail`. Both Apex methods return the identical
 *   PayForceTransactionController.TransactionDetail shape, which is what makes one presentational
 *   component here correct for both.
 *
 * OPENING AND CLOSING
 *   A native <dialog>, shown with .showModal() - see the HTML comment for why. openDialog() and
 *   closeDialog() are the imperative calls a parent makes (through a template reference) to show
 *   and hide it; `close` is dispatched whenever the dialog actually closes, from the X button, from
 *   Escape, or from a parent's own closeDialog() call, so a parent has exactly one place to reset
 *   whatever state (a selected row, a selected payment id) it keeps about "which one is open".
 */
const STATUS_TONE = {
    Captured: 'pf-detail-ok',
    Authorized: 'pf-detail-info',
    Pending: 'pf-detail-warn',
    Failed: 'pf-detail-danger',
    Refunded: 'pf-detail-warn',
    'Partially Refunded': 'pf-detail-warn',
    Disputed: 'pf-detail-danger',
    Voided: 'pf-detail-danger'
};

const EMPTY_VALUE = '—';

export default class PayforceTransactionDetail extends LightningElement {
    /** The raw TransactionDetail from Apex, or undefined/null while nothing has loaded yet. */
    @api rawDetail;

    /** True while the parent's Apex call is outstanding. */
    @api loading = false;

    /** A payer-safe message, set by the parent when its Apex call failed. */
    @api error = '';

    /** What document.body.style.overflow was before this dialog locked page scroll. */
    _bodyOverflow = null;

    /** Opens the dialog. Safe to call before rawDetail arrives - loading/error carry the state. */
    @api
    openDialog() {
        // showModal() alone does not reliably stop the page underneath from scrolling on every
        // platform (touch browsers in particular), so page scroll is locked explicitly, the same
        // as the merchant console's own detail dialog did before this component existed.
        if (typeof document !== 'undefined' && document.body) {
            this._bodyOverflow = document.body.style.overflow;
            document.body.style.overflow = 'hidden';
        }
        const dialog = this.template.querySelector('.pf-detail-dialog');
        if (dialog && typeof dialog.showModal === 'function' && !dialog.open) {
            dialog.showModal();
        }
    }

    /** Closes the dialog. Triggers the same native `close` event a payer's own click would. */
    @api
    closeDialog() {
        const dialog = this.template.querySelector('.pf-detail-dialog');
        if (dialog && dialog.open) {
            dialog.close();
        }
    }

    handleCloseClick() {
        this.closeDialog();
    }

    /**
     * The dialog's own native close event - fires for closeDialog()'s dialog.close() call, but also
     * for the Escape key, which the browser handles entirely on its own without either parent ever
     * calling closeDialog(). Restoring scroll and re-dispatching here, rather than in closeDialog(),
     * is what makes Escape and the × button behave identically for whichever parent is listening.
     */
    handleDialogClosed() {
        if (typeof document !== 'undefined' && document.body) {
            document.body.style.overflow = this._bodyOverflow || '';
        }
        this.dispatchEvent(new CustomEvent('close'));
    }

    get hasDetail() {
        return Boolean(this.rawDetail) && !this.loading && !this.error;
    }

    get detailTitle() {
        return this.rawDetail ? this.rawDetail.name : 'Loading…';
    }

    get detailStatusTone() {
        const status = this.rawDetail ? this.rawDetail.status : '';
        return `pf-detail-badge pf-detail-badge-lg ${STATUS_TONE[status] || ''}`;
    }

    /** Adds every formatted/derived field the template reads, without mutating the Apex response. */
    get detail() {
        const data = this.rawDetail;
        if (!data) {
            return null;
        }
        const refundRows = (data.refunds || []).map((r) => ({
            ...r,
            amountText: this.money(r.amount, data.currencyCode),
            processedText: this.dateTime(r.processedDate)
        }));
        return {
            ...data,
            amountText: this.money(data.amount, data.currencyCode),
            createdText: this.dateTime(data.createdDate),
            capturedText: data.capturedDate ? this.dateTime(data.capturedDate) : EMPTY_VALUE,
            hasGatewayFailure: Boolean(data.gatewayResponseCode || data.gatewayErrorMessage),
            hasPaymentLink: Boolean(data.paymentLinkId),
            payerDisplay: data.payerName || data.payerAccountName || EMPTY_VALUE,
            linkCreatedByDisplay: data.linkCreatedByName || EMPTY_VALUE,
            linkCreatedText: data.linkCreatedDate ? this.dateTime(data.linkCreatedDate) : EMPTY_VALUE,
            hasRefunds: refundRows.length > 0,
            refundRows
        };
    }

    money(value, currencyCode) {
        if (value === null || value === undefined) {
            return EMPTY_VALUE;
        }
        try {
            return new Intl.NumberFormat(undefined, {
                style: 'currency',
                currency: currencyCode || 'USD',
                maximumFractionDigits: 2
            }).format(Number(value));
        } catch (e) {
            return `${currencyCode || ''} ${value}`.trim();
        }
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
}