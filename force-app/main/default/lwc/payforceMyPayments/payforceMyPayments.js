import { LightningElement, api, wire } from 'lwc';
import getMyPayments from '@salesforce/apex/PayForceMyPaymentsController.getMyPayments';
import getMyEmiPlans from '@salesforce/apex/PayForceMyPaymentsController.getMyEmiPlans';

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

/**
 * The rail. Icons come from payforceIcon's 24x24 stroke set, so they match the merchant console's.
 *
 * "Overview" and "Instalments" rather than "Home" and "EMI": the rail is a list of sections, and a
 * section called Home inside a page that is already home says nothing, while EMI sat oddly beside
 * a heading that reads "Your instalment plans". The keys are untouched - `emi` is still `emi`
 * everywhere in this file and in the checkout's c__emi parameter.
 */
const NAV = [
    { key: 'home', label: 'Overview', icon: 'gauge' },
    { key: 'transactions', label: 'Transactions', icon: 'receipt' },
    { key: 'emi', label: 'Instalments', icon: 'wallet' },
    { key: 'refunds', label: 'Refunds', icon: 'rotateLeft' }
];

/** The status chips over the transactions table. Refunded covers all three refund states. */
const FILTERS = [
    { key: 'all', label: 'All' },
    { key: 'completed', label: 'Completed' },
    { key: 'authorized', label: 'Authorized' },
    { key: 'refunded', label: 'Refunded' }
];

export default class PayforceMyPayments extends LightningElement {
    /**
     * Where the Pay button sends the payer. A design attribute for the same reason
     * payforceLinkLanding's checkoutPath is one: moving or renaming the Checkout page is an
     * Experience Builder edit, not a code change.
     */
    @api checkoutPath = '/checkout';

    rows = [];
    loaded = false;
    error;

    emiPlans = [];
    emiLoaded = false;
    emiError;

    /**
     * Which of the four sections the rail is showing.
     *
     * Sections inside this component rather than four site pages, deliberately. They all read the
     * two payer-scoped Apex calls that are already loaded, so switching costs nothing and adds no
     * route, no navigation menu, and no second place for the scoping to be got wrong. Overview is
     * the default because it is where the checkout returns the payer to.
     */
    tab = 'home';

    /** Which status chip is pressed on the transactions table. Reset whenever a section is opened. */
    statusFilter = 'all';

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

    @wire(getMyEmiPlans)
    wiredEmiPlans({ data, error }) {
        if (data) {
            this.emiPlans = data.map((p) => this.decoratePlan(p));
            this.emiLoaded = true;
            this.emiError = undefined;
        } else if (error) {
            this.emiLoaded = true;
            this.emiError = this.readError(error);
        }
    }

    /**
     * One plan, with its instalments turned into rows the template can render without logic.
     *
     * The Pay button is on the instalment rather than the plan because that is the decision being
     * made: a payer looking at four instalments is choosing which to settle, and one button for
     * the whole plan would answer a question nobody asked.
     */
    decoratePlan(plan) {
        const instalments = (plan.instalments || []).map((i) => {
            const paid = i.paid === true;
            return {
                key: `${plan.requestId}-${i.instalmentNumber}`,
                label: `EMI ${i.instalmentNumber}`,
                amountText: this.money(i.amount, plan.currencyCode),
                paid,
                status: paid ? 'Paid' : 'Unpaid',
                statusClass: paid ? 'pf-mp-pill pf-mp-ok' : 'pf-mp-pill pf-mp-wait',
                // A button only where there is something to pay and somewhere to pay it.
                canPay: !paid && plan.payable === true,
                token: plan.linkToken,
                number: i.instalmentNumber
            };
        });

        const paidCount = instalments.filter((i) => i.paid).length;
        const months = Number(plan.months) || instalments.length;
        // The first instalment that is both unpaid and payable - what Overview offers a button for.
        const next = instalments.find((i) => i.canPay);
        const termsText = plan.noCost
            ? `${plan.months} months, No-Cost EMI`
            : `${plan.months} months at ${this.trimRate(plan.interestRate)}% a year`;

        return {
            ...plan,
            key: plan.requestId,
            instalmentRows: instalments,
            totalText: this.money(plan.totalPayable, plan.currencyCode),
            dueText: this.money(plan.amountDue, plan.currencyCode),
            progressText: `${paidCount} of ${plan.months} paid`,
            termsText,
            metaText: [plan.merchantName, plan.reference].filter((p) => p).join(' \u00b7 '),
            summaryText: [plan.merchantName, termsText].filter((p) => p).join(' \u00b7 '),
            /*
             * The progress text as a shape. A payer holding two plans compares them by glancing
             * down the meters; reading "1 of 3 paid" twice is work the eye should not have to do.
             */
            meterStyle: `width: ${months ? Math.round((paidCount / months) * 100) : 0}%`,
            hasNextPay: Boolean(next),
            nextPayNumber: next ? next.number : '',
            nextPayLabel: next ? `Pay EMI ${next.number}` : '',
            settled: plan.amountDue === 0,
            // Stale link, but money still owed: say so rather than showing dead buttons.
            stale: plan.amountDue > 0 && plan.payable !== true
        };
    }

    /** 14.00 reads as a rate someone measured; 14 reads as a rate someone set. */
    trimRate(rate) {
        const value = Number(rate);
        return Number.isFinite(value) ? String(Number(value.toFixed(2))) : '0';
    }

    /**
     * Opens the checkout for one instalment.
     *
     * A full page load rather than an in-place render: Checkout is its own site page with its own
     * login gate, and the token belongs in the address so a payer who reloads or comes back from
     * Stripe lands on the same payment rather than nowhere. c__emi names the instalment they
     * pressed, which the checkout ticks for them - it is a starting point, not an instruction, and
     * they can still change it there before paying.
     */
    handlePayInstalment(event) {
        const { token, number } = event.currentTarget.dataset;
        if (!token) {
            return;
        }
        const base = (this.checkoutPath || '/checkout').trim() || '/checkout';
        const joiner = base.includes('?') ? '&' : '?';
        window.location.assign(
            `${base}${joiner}t=${encodeURIComponent(token)}&c__emi=${encodeURIComponent(number)}`
        );
    }

    // ---------------------------------------------------------------- one payment, in full

    /**
     * The row the payer has opened, or undefined.
     *
     * Held as the decorated row rather than an id, because everything the panel shows is already
     * on it - the list was never a summary of something richer waiting behind a second call.
     */
    selectedRow;

    get hasSelection() {
        return Boolean(this.selectedRow);
    }

    /**
     * The detail, as label/value pairs.
     *
     * A list rather than a block of markup so the panel renders only what this payment actually
     * has: a refund line appears because there was a refund, not because every payment gets an
     * empty one. Nothing is invented - every value here came from the same payer-scoped Apex call
     * that built the row.
     */
    get detailRows() {
        const row = this.selectedRow;
        if (!row) {
            return [];
        }
        const lines = [
            { key: 'merchant', label: 'Merchant', value: row.merchantName },
            { key: 'date', label: 'Date', value: row.paidOnText },
            { key: 'amount', label: 'Amount', value: row.amountText },
            { key: 'status', label: 'Status', value: row.status }
        ];
        if (row.refundStatus) {
            lines.push({ key: 'refundStatus', label: 'Refund', value: row.refundStatus });
        }
        if (row.refundedAmount) {
            lines.push({
                key: 'refunded',
                label: 'Refunded',
                value: this.money(row.refundedAmount, row.currencyCode)
            });
        }
        if (row.currencyCode) {
            lines.push({ key: 'currency', label: 'Currency', value: row.currencyCode });
        }
        lines.push({ key: 'id', label: 'Record', value: row.paymentId });
        return lines.filter((line) => line.value !== null && line.value !== undefined && line.value !== '');
    }

    handleOpenRow(event) {
        const id = event.currentTarget.dataset.id;
        this.selectedRow = this.rows.find((r) => r.paymentId === id);
    }

    handleCloseRow() {
        this.selectedRow = undefined;
    }

    /** Escape closes it, because a panel that traps you is worse than no panel. */
    handleDetailKey(event) {
        if (event.key === 'Escape') {
            this.handleCloseRow();
        }
    }

    /** The scrim closes; a click inside it must not travel up and close it again. */
    stopClick(event) {
        event.stopPropagation();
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

    // ---------------------------------------------------------------- the rail

    get isHome() {
        return this.tab === 'home';
    }

    get tabs() {
        return NAV.map((n) => ({
            ...n,
            cls: this.tab === n.key ? 'pf-mp-nav-item pf-mp-nav-on' : 'pf-mp-nav-item',
            current: this.tab === n.key ? 'page' : 'false',
            showBadge: n.key === 'emi' && this.unpaidCount > 0,
            badge: String(this.unpaidCount)
        }));
    }

    /**
     * What the rail's badge counts: instalments still to pay, across every plan.
     *
     * On the rail rather than inside the section, because it is the one number on this page a payer
     * needs before they have decided where to look.
     */
    get unpaidCount() {
        return this.emiPlans.reduce(
            (n, p) => n + p.instalmentRows.filter((i) => !i.paid).length,
            0
        );
    }

    get isEmi() {
        return this.tab === 'emi';
    }

    get hasEmiPlans() {
        return this.isEmi && this.emiPlans.length > 0;
    }

    get showEmiEmpty() {
        return this.isEmi && this.emiLoaded && !this.emiError && this.emiPlans.length === 0;
    }

    get showEmiLoading() {
        return this.isEmi && !this.emiLoaded;
    }

    handleTab(event) {
        this.tab = event.currentTarget.dataset.tab;
        // Opening a section should show all of it. A chip left pressed from last time is a trap.
        this.statusFilter = 'all';
    }

    get filters() {
        return FILTERS.map((f) => ({
            ...f,
            cls: this.statusFilter === f.key ? 'pf-mp-chip pf-mp-chip-on' : 'pf-mp-chip',
            pressed: this.statusFilter === f.key ? 'true' : 'false'
        }));
    }

    /* Refunds is already a filtered view; a second row of filters over it would only subtract. */
    get showFilters() {
        return this.tab === 'transactions' && this.rows.length > 0;
    }

    handleFilter(event) {
        this.statusFilter = event.currentTarget.dataset.filter;
    }

    get filtered() {
        return this.tab === 'transactions' && this.statusFilter !== 'all';
    }

    /**
     * Transactions is everything. Refunds is the subset money has come back on, or been asked for.
     * The chips then narrow Transactions further, and only Transactions.
     */
    get visibleRows() {
        const scoped =
            this.tab === 'refunds'
                ? this.rows.filter((r) => r.refundStatus || REFUND_STATUSES.has(r.status))
                : this.rows;

        if (!this.filtered) {
            return scoped;
        }
        if (this.statusFilter === 'refunded') {
            return scoped.filter((r) => REFUND_STATUSES.has(r.status));
        }
        if (this.statusFilter === 'completed') {
            return scoped.filter((r) => r.status === 'Completed');
        }
        return scoped.filter((r) => r.status === 'Authorized');
    }

    get hasRows() {
        return !this.isHome && !this.isEmi && this.visibleRows.length > 0;
    }

    get showEmpty() {
        return this.loaded && !this.error && !this.isHome && !this.isEmi && this.visibleRows.length === 0;
    }

    get showHomeEmpty() {
        return this.loaded && !this.error && this.isHome && this.rows.length === 0;
    }

    /* The instalment sections have their own loading line; two at once reads as two failures. */
    get showLoading() {
        return !this.loaded && !this.isEmi;
    }

    /** Overview shows the newest few. The whole list is one rail click away under Transactions. */
    get homeRows() {
        return this.rows.slice(0, 6);
    }

    get hasHomeRows() {
        return this.isHome && this.rows.length > 0;
    }

    get hasHomePlans() {
        return this.isHome && this.emiPlans.length > 0;
    }

    get listTitle() {
        return this.tab === 'refunds' ? 'Refund requests' : 'All activity';
    }

    get headTitle() {
        if (this.tab === 'refunds') {
            return 'Your refunds';
        }
        if (this.tab === 'emi') {
            return 'Your instalment plans';
        }
        return this.tab === 'transactions' ? 'Your transactions' : 'Your payments';
    }

    get headBlurb() {
        if (this.tab === 'refunds') {
            return 'Money you have asked for back, and where each request has got to.';
        }
        if (this.tab === 'emi') {
            return 'What you have paid off so far, and what is still to pay.';
        }
        return this.tab === 'transactions'
            ? 'Everything you have paid here, and what happened to it.'
            : 'A summary of what you have paid here.';
    }

    get emptyTitle() {
        // A filter that matches nothing is not an account with nothing in it - say which it is.
        if (this.filtered) {
            return 'Nothing with that status';
        }
        return this.tab === 'refunds' ? 'No refunds yet' : 'No payments yet';
    }

    get emptyBody() {
        if (this.filtered) {
            return 'None of your payments is at that stage. Pick All to see the rest.';
        }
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
        /*
         * Authorized means the card is held but the money has not been taken yet. Counting that as
         * paid would tell the payer something that is not true of their bank balance, so it gets
         * its own cell instead of being folded into the total.
         */
        const awaiting = this.rows.filter((r) => r.status === 'Authorized').length;

        return {
            count: this.rows.length,
            awaiting,
            // Amber only when there is something waiting; a coloured zero is an alarm about nothing.
            awaitingClass: awaiting > 0 ? 'pf-mp-cell-n pf-mp-cell-wait' : 'pf-mp-cell-n',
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