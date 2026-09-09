import { LightningElement, wire } from 'lwc';
import getMyPayments from '@salesforce/apex/PayForceMyPaymentsController.getMyPayments';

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
/** A payment belongs on the Refunds tab once money has been asked for or sent back. */
const REFUND_STATUSES = new Set(['Refunded', 'Partly refunded', 'Refund requested']);

export default class PayforceMyPayments extends LightningElement {
    rows = [];
    loaded = false;
    error;

    /**
     * Which of the three views is showing.
     *
     * Tabs inside this component rather than three site pages, deliberately. All three read the one
     * payer-scoped Apex call that is already loaded, so switching costs nothing and adds no route,
     * no navigation menu, and no second place for the scoping to be got wrong. Home is the default
     * because it is where the checkout returns the payer to.
     */
    tab = 'home';

    /** The reference from the redirect, if the payer has just come back from paying. */
    justPaid;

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
    wiredPayments({ data, error }) {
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
        const paidOnText = this.when(row.paidOn);
        return {
            ...row,
            key: row.paymentId,
            amountText: this.money(row.amount, row.currencyCode),
            paidOnText,
            /*
             * Merchant and date on one line under the reference. They are both context for the same
             * payment and neither earns a column of its own; giving the amount that space instead
             * is what lets it be read down the list without hunting.
             */
            metaText: [row.merchantName, paidOnText].filter((p) => p).join(' · '),
            statusClass: this.toneFor(row.status)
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

    // ---------------------------------------------------------------- the three tabs

    get isHome() {
        return this.tab === 'home';
    }

    get tabs() {
        return [
            { key: 'home', label: 'Home', cls: this.tabClass('home') },
            { key: 'transactions', label: 'Transactions', cls: this.tabClass('transactions') },
            { key: 'refunds', label: 'Refunds', cls: this.tabClass('refunds') }
        ];
    }

    tabClass(key) {
        return this.tab === key ? 'pf-mp-tab pf-mp-tab-on' : 'pf-mp-tab';
    }

    handleTab(event) {
        this.tab = event.currentTarget.dataset.tab;
    }

    /** Transactions is everything. Refunds is the subset money has come back on, or been asked for. */
    get visibleRows() {
        return this.tab === 'refunds'
            ? this.rows.filter((r) => r.refundStatus || REFUND_STATUSES.has(r.status))
            : this.rows;
    }

    get hasRows() {
        return !this.isHome && this.visibleRows.length > 0;
    }

    get showEmpty() {
        return this.loaded && !this.error && !this.isHome && this.visibleRows.length === 0;
    }

    get showHomeEmpty() {
        return this.loaded && !this.error && this.isHome && this.rows.length === 0;
    }

    get headTitle() {
        if (this.tab === 'refunds') {
            return 'Your refunds';
        }
        return this.tab === 'transactions' ? 'Your transactions' : 'Your payments';
    }

    get headBlurb() {
        if (this.tab === 'refunds') {
            return 'Money you have asked for back, and where each request has got to.';
        }
        return this.tab === 'transactions'
            ? 'Everything you have paid here, and what happened to it.'
            : 'A summary of what you have paid here.';
    }

    get emptyTitle() {
        return this.tab === 'refunds' ? 'No refunds yet' : 'No payments yet';
    }

    get emptyBody() {
        return this.tab === 'refunds'
            ? 'A refund appears here once you ask for one.'
            : 'A payment appears here as soon as one of your payment links is paid.';
    }

    /**
     * The Home tab: what the payer has paid, at a glance.
     *
     * Totals are summed only within the currency most of their payments are in. Adding different
     * currencies together would produce a figure that is not money in any of them, so a payer with
     * a mixed history is told which currency the totals are for rather than shown a wrong one.
     */
    get summary() {
        if (!this.rows.length) {
            return null;
        }
        const counts = {};
        this.rows.forEach((r) => {
            const code = r.currencyCode || 'USD';
            counts[code] = (counts[code] || 0) + 1;
        });
        const main = Object.keys(counts).sort((a, b) => counts[b] - counts[a])[0];
        const inMain = this.rows.filter((r) => (r.currencyCode || 'USD') === main);

        return {
            count: this.rows.length,
            /*
             * Authorized means the card is held but the money has not been taken yet. Counting that
             * as paid would tell the payer something that is not true of their bank balance, so it
             * gets its own tile instead of being folded into the total.
             */
            awaiting: this.rows.filter((r) => r.status === 'Authorized').length,
            totalText: this.money(inMain.reduce((sum, r) => sum + (r.amount || 0), 0), main),
            refundedText: this.money(inMain.reduce((sum, r) => sum + (r.refundedAmount || 0), 0), main),
            mixed: Object.keys(counts).length > 1,
            mainCurrency: main
        };
    }

    get bannerText() {
        return this.justPaid
            ? `Payment received. Reference ${this.justPaid}.`
            : 'Payment received.';
    }

    get showBanner() {
        return this.justPaid !== undefined;
    }

    /*
     * There is no Request refund button any more, so the handler that drove it, its busy plumbing
     * and the notice it wrote are gone with it rather than left behind unreachable. The payer reads
     * refund status on the Refunds tab; asking for one is the merchant's to offer.
     *
     * PayForceMyPaymentsController.requestRefund is untouched and still enforces its own ownership
     * check, so putting the button back is a template change and nothing more.
     */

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