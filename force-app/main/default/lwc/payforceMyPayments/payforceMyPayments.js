import { LightningElement, api, wire } from 'lwc';
import getMyPayments from '@salesforce/apex/PayForceMyPaymentsController.getMyPayments';
import getMyEmiPlans from '@salesforce/apex/PayForceMyPaymentsController.getMyEmiPlans';
import getMyPendingPayments from '@salesforce/apex/PayForceMyPaymentsController.getMyPendingPayments';
import getPaymentDetail from '@salesforce/apex/PayForceMyPaymentsController.getPaymentDetail';
import getRecentActivity from '@salesforce/apex/PayForceMyPaymentsController.getRecentActivity';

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
 * Where the bell remembers when this payer last opened it. A browser-local convenience, not a
 * record of anything - it only decides which of Apex's own rows are drawn with the "new" dot, and
 * losing it (a different device, a cleared browser) costs nothing worse than a few older rows
 * looking new again for one visit.
 */
const ACTIVITY_LAST_SEEN_KEY = 'pf_mp_activity_last_seen';
/** How often the bell asks Apex for anything new while this page stays open. */
const ACTIVITY_POLL_MS = 45000;
const ACTIVITY_BADGE_CAP = 9;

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
    { key: 'awaiting', label: 'Awaiting payment' },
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

    /**
     * Links the payer was sent and has not paid (QA BUG-058): opened and abandoned, or never
     * opened. Held apart from `rows` on purpose - everything built on `rows` (Overview totals, the
     * Refunds section, the status chips) means money that has moved, and an unpaid request is not
     * that. Only the Transactions list merges the two, in visibleRows.
     */
    pendingRows = [];

    emiPlans = [];
    emiLoaded = false;
    emiError;
    /** The raw rows Apex returned, kept so toggling a plan open/closed can re-decorate without a
     *  fresh wire call - see handleTogglePlan. */
    _rawEmiPlans = [];
    /** Which plans (by requestId) the payer has clicked open. Survives a data refresh. */
    expandedPlanIds = new Set();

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

    /** Current page (1-based) for the Transactions / Refunds table, 20 rows per page. */
    currentPage = 1;

    /** Current page (1-based) for the Instalment plans list, 20 plans per page. */
    emiPage = 1;

    /** The reference from the redirect, if the payer has just come back from paying. */
    justPaid;

    /* ---------------------------------------------------------------------------------------
     * The bell
     * ------------------------------------------------------------------------------------- */

    activityItems = [];
    activityOpen = false;
    activityLoaded = false;
    _activityPollHandle;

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

        this.loadActivity();
        this.loadPending();
        // A poll rather than a push: a new link or a completed payment can be written by an
        // internal user, a Stripe webhook or the nightly EMI auto-charge batch, none of which are
        // this payer's own browser session - there is nobody here to notify in the same request.
        this._activityPollHandle = window.setInterval(() => {
            this.loadActivity();
            this.loadPending();
        }, ACTIVITY_POLL_MS);
        // Coming back to this tab (or to the page through the browser's Back button) after leaving a
        // checkout unfinished is exactly when the unpaid request has to be there, not 45 seconds on.
        this._onVisible = () => {
            if (document.visibilityState === 'visible') {
                this.loadPending();
            }
        };
        document.addEventListener('visibilitychange', this._onVisible);
        window.addEventListener('pageshow', this._onVisible);
    }

    disconnectedCallback() {
        if (this._activityPollHandle) {
            window.clearInterval(this._activityPollHandle);
        }
        if (this._onVisible) {
            document.removeEventListener('visibilitychange', this._onVisible);
            window.removeEventListener('pageshow', this._onVisible);
        }
    }

    /**
     * Imperative rather than @wire: an unpaid request is the one thing here that changes while the
     * payer is away, so it must not be served from a cache. A failure leaves whatever was showing -
     * the history underneath is the part that must not fail alongside it.
     */
    async loadPending() {
        try {
            const data = await getMyPendingPayments();
            this.pendingRows = (data || []).map((r) => this.decoratePending(r));
            if (this.statusFilter === 'awaiting' && this.pendingRows.length === 0) {
                this.statusFilter = 'all';
            }
        } catch (e) {
            /* Keep the last good list. */
        }
    }

    decoratePending(row) {
        const sentText = this.when(row.sentOn);
        return {
            key: `pending-${row.requestId}`,
            isPending: true,
            requestId: row.requestId,
            reference: row.reference,
            merchantName: row.merchantName,
            amountText: this.money(row.amount, row.currencyCode),
            paidOnText: sentText ? `Sent ${sentText}` : '',
            metaText: [row.merchantName, sentText ? `Sent ${sentText}` : ''].filter((p) => p).join(' · '),
            status: 'Awaiting payment',
            statusClass: 'pf-mp-pill pf-mp-wait',
            payerDisplay: '—',
            linkCreatedByDisplay: row.linkCreatedByName || '—',
            methodDisplay: '—',
            tokenShort: '—',
            linkToken: row.linkToken
        };
    }

    /** Opens the checkout for a link. A full page load - Checkout is its own site page. */
    openCheckout(token) {
        if (!token) {
            return;
        }
        const base = (this.checkoutPath || '/checkout').trim() || '/checkout';
        const joiner = base.includes('?') ? '&' : '?';
        window.location.assign(`${base}${joiner}t=${encodeURIComponent(token)}`);
    }

    handlePayPending(event) {
        event.stopPropagation();
        this.openCheckout(event.currentTarget.dataset.token);
    }

    /** Best-effort only: a bell nobody can see the badge on is a worse failure than losing it. */
    readLastSeen() {
        try {
            const stored = window.localStorage.getItem(ACTIVITY_LAST_SEEN_KEY);
            return stored ? new Date(stored) : null;
        } catch (e) {
            return null;
        }
    }

    writeLastSeen(when) {
        try {
            window.localStorage.setItem(ACTIVITY_LAST_SEEN_KEY, when.toISOString());
        } catch (e) {
            /* Nothing persists across a reload, but this visit still works. */
        }
    }

    async loadActivity() {
        try {
            const since = this.readLastSeen();
            const items = await getRecentActivity({ since: since ? since.toISOString() : null });
            this.activityItems = (items || []).map((item) => this.decorateActivity(item));
            this.activityLoaded = true;
        } catch (e) {
            // The bell is a convenience. A payer's history underneath is the part that must not
            // fail alongside it, so this is swallowed rather than surfaced as a page-level error.
            this.activityLoaded = true;
        }
    }

    decorateActivity(item) {
        return {
            key: `${item.kind}-${item.paymentId || item.linkToken || item.occurredOn}`,
            kind: item.kind,
            icon: item.kind === 'Link' ? 'link' : 'check',
            title: item.title,
            amountText: this.money(item.amount, item.currencyCode),
            whenText: this.relativeTime(item.occurredOn),
            isLink: item.kind === 'Link',
            linkToken: item.linkToken,
            paymentId: item.paymentId
        };
    }

    relativeTime(isoString) {
        if (!isoString) {
            return '';
        }
        const then = new Date(isoString).getTime();
        const minutes = Math.max(0, Math.round((Date.now() - then) / 60000));
        if (minutes < 1) {
            return 'just now';
        }
        if (minutes < 60) {
            return `${minutes} min ago`;
        }
        const hours = Math.round(minutes / 60);
        if (hours < 24) {
            return `${hours} hour${hours > 1 ? 's' : ''} ago`;
        }
        const days = Math.round(hours / 24);
        return `${days} day${days > 1 ? 's' : ''} ago`;
    }

    get hasActivity() {
        return this.activityItems.length > 0;
    }

    get activityCount() {
        return this.activityItems.length;
    }

    get activityBadgeText() {
        return this.activityCount > ACTIVITY_BADGE_CAP ? `${ACTIVITY_BADGE_CAP}+` : String(this.activityCount);
    }

    get showActivityBadge() {
        return this.hasActivity;
    }

    get activityPanelClass() {
        return this.activityOpen ? 'pf-mp-activity-panel pf-is-open' : 'pf-mp-activity-panel';
    }

    /**
     * Opens the panel and, the moment it is opened, moves the checkpoint forward - the payer has
     * now seen everything currently in the list, so none of it should still read as new next time
     * the badge is computed. What is already showing in the panel stays visible until it closes;
     * only the COUNT resets, so nothing the payer is looking at vanishes out from under them.
     */
    handleToggleActivity() {
        this.activityOpen = !this.activityOpen;
        if (this.activityOpen) {
            this.writeLastSeen(new Date());
        }
    }

    handleCloseActivity() {
        this.activityOpen = false;
    }

    handleActivityItemClick(event) {
        const { kind, token, id } = event.currentTarget.dataset;
        this.activityOpen = false;
        if (kind === 'Link' && token) {
            const base = (this.checkoutPath || '/checkout').trim() || '/checkout';
            const joiner = base.includes('?') ? '&' : '?';
            window.location.assign(`${base}${joiner}t=${encodeURIComponent(token)}`);
            return;
        }
        if (kind === 'Payment' && id) {
            this.openDetail(id);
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
            this._rawEmiPlans = data;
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
        // Computed once, ahead of the row map: a row with money still owed on it reads as "Unpaid"
        // only while the plan could still take a payment. Once the link itself is the problem, every
        // such row is the same problem, not a payer's oversight - the badge should say so.
        const stale = plan.amountDue > 0 && plan.payable !== true;
        const instalments = (plan.instalments || []).map((i) => {
            const paid = i.paid === true;
            const expired = !paid && stale;
            return {
                key: `${plan.requestId}-${i.instalmentNumber}`,
                label: `EMI ${i.instalmentNumber}`,
                amountText: this.money(i.amount, plan.currencyCode),
                paid,
                status: paid ? 'Paid' : expired ? 'Link expired' : 'Unpaid',
                statusClass: paid
                    ? 'pf-mp-pill pf-mp-ok'
                    : expired
                    ? 'pf-mp-pill pf-mp-expired'
                    : 'pf-mp-pill pf-mp-wait',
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
        const expanded = this.expandedPlanIds.has(plan.requestId);

        return {
            ...plan,
            key: plan.requestId,
            instalmentRows: instalments,
            totalText: this.money(plan.totalPayable, plan.currencyCode),
            dueText: this.money(plan.amountDue, plan.currencyCode),
            /* Whether EMI 1..N are showing under the header - see handleTogglePlan. Starts
             * collapsed: a payer with several plans sees every summary at a glance first, and
             * opens the ones they actually want the instalment-by-instalment view of. */
            expanded,
            chevronClass: expanded ? 'pf-mp-plan-chevron pf-is-open' : 'pf-mp-plan-chevron',
            cardClass: stale ? 'pf-mp-card pf-mp-plan pf-mp-plan--expired' : 'pf-mp-card pf-mp-plan',
            principalText: this.money(plan.principal, plan.currencyCode),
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
            stale,
            planStatusText: plan.amountDue === 0 ? 'Paid' : stale ? 'Link expired' : 'Active',
            planStatusClass:
                plan.amountDue === 0
                    ? 'pf-mp-pill pf-mp-ok'
                    : stale
                    ? 'pf-mp-pill pf-mp-expired'
                    : 'pf-mp-pill pf-mp-wait'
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

    /**
     * Expands or collapses one plan's instalment rows (EMI 1..N, each with its amount, status and
     * Pay button). The summary header - reference, merchant, terms, progress, totals, the meter -
     * stays visible either way; only the row-by-row breakdown underneath is what this toggles.
     *
     * Toggled in memory and re-derived from _rawEmiPlans rather than patching the decorated row in
     * place - decoratePlan is the one place that knows how to build a row, and keeping it that way
     * means this handler cannot drift from what a fresh wire response would produce.
     */
    handleTogglePlan(event) {
        const requestId = event.currentTarget.dataset.request;
        if (!requestId) {
            return;
        }
        if (this.expandedPlanIds.has(requestId)) {
            this.expandedPlanIds.delete(requestId);
        } else {
            this.expandedPlanIds.add(requestId);
        }
        this.emiPlans = this._rawEmiPlans.map((p) => this.decoratePlan(p));
    }

    // ---------------------------------------------------------------- one payment, in full
    //
    // The modal itself is c/payforceTransactionDetail, shared with the merchant console's own
    // payforceTransactions so a payer and an operator see one payment described the same way. This
    // page's job is only to fetch the payer-scoped detail (getPaymentDetail, which refuses anything
    // that is not this payer's own) and hand it to the shared component.

    selectedPaymentId;
    detailData;
    detailLoading = false;
    detailError;

    /**
     * Opens the payment named on the row or button that was activated - the whole row and its
     * explicit View button both call this, so either one opens the same modal the same way.
     */
    async handleOpenRow(event) {
        event.stopPropagation();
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
            const data = await getPaymentDetail({ paymentId });
            // A second click landing before the first round trip finished must not let a stale
            // response overwrite whichever payment the payer is looking at now.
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

    // ---------------------------------------------------------------- one payment, printed
    //
    // A separate action from View, on its own separate overlay (c/payforceReceipt): pressing Print
    // opens the receipt and hands it straight to the browser's print dialog, rather than making the
    // payer open the full detail panel first and look for a print action inside it.

    receiptData;
    receiptLoading = false;
    receiptError;

    async handlePrintRow(event) {
        event.stopPropagation();
        const paymentId = event.currentTarget.dataset.id;
        if (!paymentId) {
            return;
        }
        this.receiptData = undefined;
        this.receiptError = undefined;
        this.receiptLoading = true;
        const dialog = this.template.querySelector('c-payforce-receipt');
        if (dialog) {
            dialog.openDialog();
        }

        try {
            const data = await getPaymentDetail({ paymentId });
            this.receiptData = data;
            // Waits a tick so the dialog has actually painted the fetched data before printNow reads
            // it - printNow is a no-op until rawReceipt is set anyway, but this keeps the printed
            // content from racing the reactive re-render that sets it. printNow prints through a
            // hidden iframe on this same page rather than a popup window, so unlike the timing this
            // component used to need to preserve, nothing about waiting here can block the print.
            Promise.resolve().then(() => {
                const receipt = this.template.querySelector('c-payforce-receipt');
                if (receipt) {
                    receipt.printNow();
                }
            });
        } catch (e) {
            this.receiptError = this.readError(e);
        } finally {
            this.receiptLoading = false;
        }
    }

    handleReceiptClosed() {
        this.receiptData = undefined;
        this.receiptError = undefined;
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
            statusClass: this.toneFor(row.status),
            payerDisplay: row.payerName || '—',
            linkCreatedByDisplay: row.linkCreatedByName || '—',
            methodDisplay: row.methodType || '—',
            tokenShort: row.gatewayToken ? `${row.gatewayToken.slice(0, 14)}…` : '—'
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
        this.currentPage = 1;
        this.emiPage = 1;
    }

    get filters() {
        // The Awaiting chip only exists while something is awaiting - a chip that always answers
        // "nothing" is noise, and one left pressed over an empty list would hide the chips too.
        return FILTERS.filter((f) => f.key !== 'awaiting' || this.pendingRows.length > 0).map((f) => ({
            ...f,
            cls: this.statusFilter === f.key ? 'pf-mp-chip pf-mp-chip-on' : 'pf-mp-chip',
            pressed: this.statusFilter === f.key ? 'true' : 'false'
        }));
    }

    /* Refunds is already a filtered view; a second row of filters over it would only subtract. */
    get showFilters() {
        return this.tab === 'transactions' && (this.rows.length > 0 || this.pendingRows.length > 0);
    }

    handleFilter(event) {
        this.statusFilter = event.currentTarget.dataset.filter;
        this.currentPage = 1;
    }

    get filtered() {
        return this.tab === 'transactions' && this.statusFilter !== 'all';
    }

    /**
     * Transactions is everything. Refunds is the subset money has come back on, or been asked for.
     * The chips then narrow Transactions further, and only Transactions.
     */
    get visibleRows() {
        // Unpaid requests lead the Transactions list - they are what needs the payer's attention -
        // and appear under All and their own chip only. Every other chip is about money that moved.
        if (this.tab === 'transactions' && this.statusFilter === 'awaiting') {
            return this.pendingRows;
        }
        const scoped =
            this.tab === 'refunds'
                ? this.rows.filter((r) => r.refundStatus || REFUND_STATUSES.has(r.status))
                : this.tab === 'transactions' && !this.filtered
                ? [...this.pendingRows, ...this.rows]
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

    pageInfo(list, page, pageSize = 20) {
        const total = list.length;
        const totalPages = Math.max(1, Math.ceil(total / pageSize));
        const safePage = Math.min(Math.max(1, page), totalPages);
        const start = (safePage - 1) * pageSize;
        const end = Math.min(start + pageSize, total);
        return {
            items: list.slice(start, start + pageSize),
            totalPages,
            safePage,
            showPagination: total > pageSize,
            isFirstPage: safePage <= 1,
            isLastPage: safePage >= totalPages,
            summary: `Showing ${start + 1}\u2013${end} of ${total} (Page ${safePage} of ${totalPages})`
        };
    }

    get pagedRows() {
        return this.pageInfo(this.visibleRows, this.currentPage).items;
    }

    get showPagination() {
        return this.pageInfo(this.visibleRows, this.currentPage).showPagination;
    }

    get isFirstPage() {
        return this.pageInfo(this.visibleRows, this.currentPage).isFirstPage;
    }

    get isLastPage() {
        return this.pageInfo(this.visibleRows, this.currentPage).isLastPage;
    }

    get pageSummary() {
        return this.pageInfo(this.visibleRows, this.currentPage).summary;
    }

    handlePrevPage() {
        const info = this.pageInfo(this.visibleRows, this.currentPage);
        if (!info.isFirstPage) {
            this.currentPage = info.safePage - 1;
        }
    }

    handleNextPage() {
        const info = this.pageInfo(this.visibleRows, this.currentPage);
        if (!info.isLastPage) {
            this.currentPage = info.safePage + 1;
        }
    }

    get pagedEmiPlans() {
        return this.pageInfo(this.emiPlans, this.emiPage, 10).items;
    }

    get showEmiPagination() {
        return this.pageInfo(this.emiPlans, this.emiPage, 10).showPagination;
    }

    get isFirstEmiPage() {
        return this.pageInfo(this.emiPlans, this.emiPage, 10).isFirstPage;
    }

    get isLastEmiPage() {
        return this.pageInfo(this.emiPlans, this.emiPage, 10).isLastPage;
    }

    get emiPageSummary() {
        return this.pageInfo(this.emiPlans, this.emiPage, 10).summary;
    }

    handlePrevEmiPage() {
        const info = this.pageInfo(this.emiPlans, this.emiPage, 10);
        if (!info.isFirstPage) {
            this.emiPage = info.safePage - 1;
        }
    }

    handleNextEmiPage() {
        const info = this.pageInfo(this.emiPlans, this.emiPage, 10);
        if (!info.isLastPage) {
            this.emiPage = info.safePage + 1;
        }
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