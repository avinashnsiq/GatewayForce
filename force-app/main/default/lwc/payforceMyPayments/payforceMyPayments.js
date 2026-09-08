import { LightningElement, wire } from 'lwc';
import { refreshApex } from '@salesforce/apex';
import getMyPayments from '@salesforce/apex/PayForceMyPaymentsController.getMyPayments';
import requestRefund from '@salesforce/apex/PayForceMyPaymentsController.requestRefund';

/**
 * payforceMyPayments
 * ------------------
 * What a signed-in payer sees on the Experience site home page: whether the payment they just made
 * went through, everything they have paid before, and a way to ask for money back.
 *
 * WHAT THIS IS NOT
 *   Not payforceTransactions. That component is the merchant's and shows the whole org's takings;
 *   putting it in front of a customer would show them everybody else's money. Every row here comes
 *   from PayForceMyPaymentsController, which filters to the caller before it returns anything, and
 *   the refund call is gated the same way on the server. Nothing on this page is trusted to scope
 *   itself in the browser.
 *
 * THE BANNER
 *   ?paid= in the URL only decides whether to show "payment received". It is not evidence and is
 *   not treated as any: the payment was confirmed against Stripe before the redirect and is
 *   already recorded, and the list underneath is read from Salesforce regardless. Somebody typing
 *   the parameter gets a banner over their own unchanged history, which costs nothing.
 */
export default class PayforceMyPayments extends LightningElement {
    rows = [];
    loaded = false;
    error;
    notice;
    busyPaymentId;

    /** The reference from the redirect, if the payer has just come back from paying. */
    justPaid;

    _wired;

    connectedCallback() {
        try {
            const paid = new URLSearchParams(window.location.search).get('paid');
            if (paid) {
                // '1' is the fallback the checkout sends when it has no reference to hand.
                this.justPaid = paid === '1' ? '' : paid;
            }
        } catch (e) {
            /* No banner. The history below is the part that matters. */
        }
    }

    @wire(getMyPayments)
    wiredPayments(result) {
        this._wired = result;
        const { data, error } = result;
        if (data) {
            this.rows = data.map((r) => this.decorate(r));
            this.loaded = true;
            this.error = undefined;
        } else if (error) {
            this.loaded = true;
            this.error = this.readError(error);
        }
    }

    decorate(row) {
        return {
            ...row,
            key: row.paymentId,
            amountText: this.money(row.amount, row.currencyCode),
            paidOnText: this.when(row.paidOn),
            statusClass: this.toneFor(row.status),
            busy: row.paymentId === this.busyPaymentId
        };
    }

    /* Semantic colour, so a refund is findable without reading every row. */
    toneFor(status) {
        if (status === 'Completed') {
            return 'pf-mp-pill pf-mp-ok';
        }
        if (status === 'Refunded' || status === 'Partly refunded') {
            return 'pf-mp-pill pf-mp-back';
        }
        if (status === 'Refund requested') {
            return 'pf-mp-pill pf-mp-wait';
        }
        return 'pf-mp-pill';
    }

    money(amount, code) {
        if (amount === null || amount === undefined) {
            return '';
        }
        try {
            return new Intl.NumberFormat(undefined, {
                style: 'currency',
                currency: code || 'USD'
            }).format(amount);
        } catch (e) {
            // An unknown currency code should not cost the payer the figure itself.
            return `${code || ''} ${amount}`.trim();
        }
    }

    when(value) {
        if (!value) {
            return '';
        }
        try {
            return new Date(value).toLocaleDateString(undefined, {
                year: 'numeric',
                month: 'short',
                day: 'numeric'
            });
        } catch (e) {
            return '';
        }
    }

    get hasRows() {
        return this.rows.length > 0;
    }

    get showEmpty() {
        return this.loaded && !this.error && this.rows.length === 0;
    }

    get bannerText() {
        return this.justPaid
            ? `Payment received. Reference ${this.justPaid}.`
            : 'Payment received.';
    }

    get showBanner() {
        return this.justPaid !== undefined;
    }

    async handleRefund(event) {
        const paymentId = event.currentTarget.dataset.id;
        this.busyPaymentId = paymentId;
        this.rows = this.rows.map((r) => ({ ...r, busy: r.paymentId === paymentId }));
        this.error = undefined;
        this.notice = undefined;
        try {
            const reference = await requestRefund({ paymentId, reasonCode: 'Customer Request' });
            this.notice = reference
                ? `Refund ${reference} requested. The merchant will review it.`
                : 'Refund requested. The merchant will review it.';
            // The row's status and its button both change, so the list is re-read rather than patched.
            await refreshApex(this._wired);
        } catch (e) {
            this.error = this.readError(e);
        } finally {
            this.busyPaymentId = undefined;
            this.rows = this.rows.map((r) => ({ ...r, busy: false }));
        }
    }

    handleDismiss() {
        this.justPaid = undefined;
        try {
            const url = new URL(window.location.href);
            url.searchParams.delete('paid');
            window.history.replaceState({}, '', url.toString());
        } catch (e) {
            /* Cosmetic. The banner is gone from the page either way. */
        }
    }

    readError(error) {
        return (
            error?.body?.message ||
            error?.body?.pageErrors?.[0]?.message ||
            error?.message ||
            'Something went wrong. Please try again.'
        );
    }
}