import { LightningElement, api, wire } from 'lwc';
import { ShowToastEvent } from 'lightning/platformShowToastEvent';
import { refreshApex } from '@salesforce/apex';
import getLinkContext from '@salesforce/apex/PayForceLinkService.getLinkContext';
import getRelatedRequests from '@salesforce/apex/PayForceLinkService.getRelatedRequests';
import getCommunityUsers from '@salesforce/apex/PayForceLinkService.getCommunityUsers';
import generateLink from '@salesforce/apex/PayForceLinkService.generateLink';
import generateEmiLink from '@salesforce/apex/PayForceLinkService.generateEmiLink';
import recordCashPayment from '@salesforce/apex/PayForceCashPaymentService.recordCashPayment';
import refundPayment from '@salesforce/apex/PayForceRefundController.refundPayment';
import schedulePayment from '@salesforce/apex/PayForceScheduledPaymentService.schedulePayment';
import startRecurringPayment from '@salesforce/apex/PayForceRecurringPaymentService.startRecurringPayment';
import getEnabledPaymentTypes from '@salesforce/apex/PayForcePaymentTypeController.getEnabledPaymentTypes';

/**
 * payforceGenerateLink
 * --------------------
 * The Request a payment card that sits on a record page, in two tabs.
 *
 * PAYMENT leads with the amount, because the amount is the only thing on the tab somebody has to
 * decide. Everything under it - how long the link lives, who it goes to, what it says - is a
 * setting on a number already chosen, so it sits below in chips rather than in a column of
 * labelled boxes competing with the figure for attention.
 *
 * TWO WAYS TO BE PAID, AND ONLY ONE OF THEM NEEDS A GATEWAY
 *   Generate link sends the payer somewhere to pay. Pay cash records money already in hand. A
 *   merchant with no live connection can still do the second, so a missing gateway disables one
 *   button rather than hiding the whole form - taking away the method that still works was the
 *   wrong response to the method that does not.
 *
 *   Cash asks twice. A link is reversible: it expires, and nobody paid anything. Recording cash
 *   writes a Captured payment on a person's word with no gateway response behind it, so the button
 *   arms on the first press and books on the second.
 *
 * The recipient box makes no distinction between an internal colleague and an external customer.
 * That is not a simplification: the link token is the whole credential, so who is on the list
 * changes nothing about the link.
 *
 * TRANSACTIONS lists payment requests rather than payments, because a request exists the moment
 * somebody asks for money while a payment only exists once somebody pays - listing payments would
 * silently drop every ask that went unanswered, which is exactly the row a person opening this tab
 * is looking for. Each row states what happened to it in a sentence rather than spreading the
 * answer across six columns that do not fit a record page sidebar.
 */

const TAB_PAYMENT = 'payment';
const TAB_TRANSACTIONS = 'transactions';

const MESSAGE_MAX = 140;

/*
 * The dot down the left of each row. Green means the money is in, amber means it is still out
 * there, red means it will not arrive without somebody doing something, grey means it is closed.
 * Four meanings rather than thirteen statuses, because a legend nobody can hold in their head is
 * a decoration.
 */
const PAYMENT_DOT = {
    Captured: 'pf-is-ok',
    Authorized: 'pf-is-wait',
    Pending: 'pf-is-wait',
    Failed: 'pf-is-bad',
    Refunded: 'pf-is-off',
    'Partially Refunded': 'pf-is-wait',
    Disputed: 'pf-is-bad',
    Voided: 'pf-is-off'
};

const REQUEST_DOT = {
    Paid: 'pf-is-ok',
    Sent: 'pf-is-wait',
    Scheduled: 'pf-is-wait',
    Draft: 'pf-is-off',
    Expired: 'pf-is-bad',
    Cancelled: 'pf-is-off'
};

/** The statuses where money actually moved, and so the only ones the collected total counts. */
const SETTLED_STATUSES = new Set(['Captured', 'Refunded', 'Partially Refunded']);

/** Mirrors PayForceScheduledPaymentService.MIN_LEAD_MINUTES. Used only to word the hint under the picker. */
const SCHEDULE_MIN_LEAD_MINUTES = 5;

/** The deployed Refund__c.Reason_Code__c values. Refund_Amount__c and Status__c are the only other writable fields. */
const REFUND_REASONS = [
    'Customer Request',
    'Duplicate Charge',
    'Fraud',
    'Product Not Received',
    'Product Unacceptable',
    'Service Cancelled',
    'Other'
];

/* Mirrors PayForceLinkService.MAX_RELATED_REQUESTS. Only used to say so when the cap is reached. */
const ROW_CAP = 50;

/* All rows are already in memory (ROW_CAP above), so paging and search both run client-side - no
 * server round trip, no debounce needed. */
const TXN_PAGE_SIZE = 10;

/**
 * The tenures the EMI modal offers. Mirrors PayForceEmiCalculator.TENURES, which is the copy that
 * decides what the server will actually quote - offering one it refuses would be a dead chip.
 */
const EMI_TENURES = [3, 6, 9, 12, 18, 24];

/** Matches PayForceEmiCalculator.MAX_ANNUAL_RATE - a typo guard, not a regulatory ceiling. */
const EMI_MAX_RATE = 100;

export default class PayforceGenerateLink extends LightningElement {
    @api recordId;

    activeTab = TAB_PAYMENT;

    context;
    isLoading = true;
    busy = false;
    error;
    result;
    cashResult;
    copied = false;

    amount;
    days = '7';
    recipients = [];
    recipientDraft = '';
    message = '';

    // 'Guest' keeps every existing caller's behaviour unchanged.
    sendToType = 'Guest';
    communityUsers = [];
    communityUsersLoaded = false;
    communityUsersError;
    selectedCommunityUserIds = [];
    communityDropdownOpen = false;

    requests = [];
    transactionsLoaded = false;
    transactionsError;
    refreshing = false;
    expandedRowId;
    transactionSearch = '';
    transactionPage = 1;

    refundRow;
    refundAmount = '';
    refundReason = '';
    refundBusy = false;
    refundError;

    showScheduleModal = false;
    scheduleAmount = '';
    scheduleWhen = '';
    scheduleDescription = '';
    scheduleEmail = '';
    scheduleBusy = false;
    scheduleError;

    showCashModal = false;
    cashConfirmError;

    showRecurringModal = false;
    recurringAmount = '';
    recurringFrequency = '';
    recurringDescription = '';
    recurringEmail = '';
    recurringBusy = false;
    recurringError;
    /*
     * Its own field rather than reusing sendToType: that one belongs to the Generate Link form and
     * stays bound to its own community-user picker (selectedCommunityUserIds, communityDropdownOpen,
     * recipients) - sharing it would mean opening this modal could silently change what Generate
     * Link has selected, or vice versa. 'Guest' matches startRecurringPayment's own default when
     * sendToType is omitted, so a merchant who never touches this toggle sees no change at all.
     */
    recurringSendToType = 'Guest';
    /*
     * Which Community user the link is raised for - picked, never typed.
     *
     * A Community link is only openable by the Experience Cloud user whose account owns it, and
     * startRecurringPayment finds that account from the address. A typed address is where that goes
     * wrong: an Experience Cloud username reads exactly like an email address and is routinely not
     * one (the user signed in as name.community@example.com may well have name@example.com on their
     * Contact), so a plausible-looking address resolves to nobody and the payer is told the payment
     * is not available to their account. Picking from the same list Generate Link offers removes the
     * guess - and its own selection state stays untouched, for the reason recurringSendToType exists.
     */
    recurringCommunityUserId;
    recurringDropdownOpen = false;

    /*
     * Defaults every button on until the Payment Type wire actually answers, rather than hiding
     * all four the instant this component loads: a slow or failed wire must never read as "every
     * type disabled" to a merchant who has configured nothing, and the buttons already worked
     * before this flag existed.
     */
    paymentTypeFlags = {
        'Generate Link': true,
        Cash: true,
        'Schedule Payment': true,
        'Recurring Payment': true,
        EMI: true
    };

    /*
     * EMI modal state, in its own block and its own fields for the reason recurringSendToType has
     * its own: three modals now offer a Guest/Community choice, and sharing one field between them
     * would mean opening one could silently change what another has selected.
     */
    showEmiModal = false;
    emiAmount = '';
    emiRate = '';
    /**
     * Which kind of plan: 'interest' or 'nocost'. Undefined until one is chosen, and nothing below
     * it is shown until then - the two ask for different things, so asking before the choice is
     * made means showing a field one of them does not have.
     */
    emiMode;
    emiMonths;
    emiDescription = '';
    emiEmail = '';
    emiCommunityUserId;
    emiDropdownOpen = false;
    emiBusy = false;
    emiError;
    emiResult;
    emiCopied = false;

    _wiredRequests;

    @wire(getEnabledPaymentTypes)
    wiredPaymentTypeFlags({ data }) {
        if (data) {
            this.paymentTypeFlags = data;
        }
    }

    @wire(getLinkContext, { recordId: '$recordId' })
    wiredContext({ data, error }) {
        if (data) {
            this.context = data;
            if (this.amount === undefined && data.suggestedAmount) {
                this.amount = Number(data.suggestedAmount).toFixed(2);
            }
            this.isLoading = false;
        } else if (error) {
            this.error = this.readError(error);
            this.isLoading = false;
        }
    }

    /*
     * Held as a whole wired result rather than destructured, because refreshApex needs the
     * provisioned object itself - handing it plain data is a silent no-op.
     */
    @wire(getRelatedRequests, { recordId: '$recordId' })
    wiredRequests(result) {
        this._wiredRequests = result;
        const { data, error } = result;
        if (data) {
            this.requests = data;
            this.transactionsError = undefined;
            this.transactionsLoaded = true;
        } else if (error) {
            this.transactionsError = this.readError(error, 'Something went wrong loading transactions.');
            this.transactionsLoaded = true;
        }
    }

    // ---------------------------------------------------------------- tabs

    get isPaymentTab() {
        return this.activeTab === TAB_PAYMENT;
    }

    get isTransactionsTab() {
        return this.activeTab === TAB_TRANSACTIONS;
    }

    get paymentTabClass() {
        return this.tabClass(TAB_PAYMENT);
    }

    get transactionsTabClass() {
        return this.tabClass(TAB_TRANSACTIONS);
    }

    tabClass(tab) {
        return this.activeTab === tab ? 'pf-gl-tab pf-is-active' : 'pf-gl-tab';
    }

    /*
     * Spelled out as strings rather than bound as booleans. aria-selected has to be present and
     * read "false" on the tab that is not chosen; an attribute that disappears leaves a screen
     * reader announcing neither tab as selected.
     */
    get paymentTabSelected() {
        return String(this.isPaymentTab);
    }

    get transactionsTabSelected() {
        return String(this.isTransactionsTab);
    }

    // ---------------------------------------------------------------- context

    get subtitle() {
        const c = this.context;
        if (!c) {
            return 'GatewayForce';
        }
        return c.recordName ? `${c.recordName} · ${c.merchantName || 'GatewayForce'}` : c.merchantName || 'GatewayForce';
    }

    get blocker() {
        return this.context && this.context.blocker ? this.context.blocker : undefined;
    }

    /*
     * Shown until one of the two methods has produced something.
     *
     * It deliberately does not hide on this.context.blocker. The blocker means no live gateway,
     * which stops a link and nothing else; hiding the form on it took away the cash button too,
     * leaving a merchant who takes money over a counter with a card that refused to do anything.
     */
    get showForm() {
        return !!this.context && !this.result && !this.cashResult;
    }

    /** Only the link needs a processor on the other end. */
    get gatewayReady() {
        return !!(this.context && this.context.gatewayReady);
    }

    get currencyCode() {
        return (this.context && this.context.currencyCode) || 'USD';
    }

    /*
     * The glyph for the big number. Intl gives it up only by formatting something and stripping the
     * digits back out, which beats a hand-kept map that goes stale the moment a currency is added
     * to the picklist. An unknown code falls back to its own letters, as a bank statement does.
     */
    get currencySymbol() {
        try {
            const parts = new Intl.NumberFormat(undefined, {
                style: 'currency',
                currency: this.currencyCode,
                maximumFractionDigits: 0
            }).formatToParts(0);
            const symbol = parts.find((p) => p.type === 'currency');
            return symbol ? symbol.value : this.currencyCode;
        } catch (e) {
            return this.currencyCode;
        }
    }

    get amountSource() {
        return this.context && this.context.suggestedAmountSource;
    }

    // ---------------------------------------------------------------- amount

    get hasAmount() {
        return Number(this.amount) > 0;
    }

    /**
     * The one-tap amounts from the suggested figure: all of it, half, or a tenth as a deposit.
     *
     * Only shown when the record actually suggested a number. Offering "Half" of nothing is a row
     * of buttons that do nothing, and a deposit is only a meaningful idea against a known total.
     */
    get quickAmounts() {
        const full = Number(this.context && this.context.suggestedAmount);
        if (!(full > 0)) {
            return [];
        }
        return [
           
        ].map((q) => {
            const value = Number(q.raw).toFixed(2);
            return {
                key: q.key,
                value,
                label: `${q.label} ${this.money(q.raw)}`,
                css: this.chipClass(value === this.amount)
            };
        });
    }

    get hasQuickAmounts() {
        return this.quickAmounts.length > 0;
    }

    // ---------------------------------------------------------------- expiry

    get dayOptions() {
        return [
            { value: '7', label: '7 days' },
            { value: '14', label: '14 days' },
            { value: '30', label: '30 days' },
            { value: '0', label: 'No limit' }
        ].map((d) => ({ ...d, css: this.chipClass(d.value === this.days) }));
    }

    get noExpiry() {
        return this.days === '0';
    }

    /* The number of days, or an infinity sign, so the badge reads at a glance either way. */
    get expiryBadge() {
        return this.noExpiry ? '∞' : this.days;
    }

    get expiryBadgeClass() {
        return this.noExpiry ? 'pf-gl-expiry-badge pf-is-open' : 'pf-gl-expiry-badge';
    }

    /** The actual date the link dies, worked out here so nobody has to count days in their head. */
    get expiryHeadline() {
        if (this.noExpiry) {
            return 'Never expires';
        }
        const when = new Date();
        when.setDate(when.getDate() + Number(this.days));
        return `Expires ${when.toLocaleDateString(undefined, {
            weekday: 'short',
            day: 'numeric',
            month: 'short',
            year: 'numeric'
        })}`;
    }

    /*
     * The no-limit case says "single use" rather than leaving it implied. A link with no expiry
     * sounds far more dangerous than it is, and the thing that actually bounds it is the use count.
     */
    get expirySubtext() {
        if (this.noExpiry) {
            return 'Single use — spent once somebody pays';
        }
        return `${this.days} days from now · single use`;
    }

    chipClass(selected) {
        return selected ? 'pf-gl-chip pf-is-on' : 'pf-gl-chip';
    }

    // ---------------------------------------------------------------- recipients

    get recipientPills() {
        return (this.recipients || []).map((value) => ({ value }));
    }

    get recipientPlaceholder() {
        return this.recipients.length ? '' : 'Send to';
    }

    get hasRecipients() {
        return this.recipients.length > 0;
    }

    // ---------------------------------------------------------------- send to type

    get isGuestType() {
        return this.sendToType !== 'Community';
    }

    get isCommunityType() {
        return this.sendToType === 'Community';
    }

    get sendToTypeOptions() {
        return [
            { value: 'Community', label: 'Community User' },
            { value: 'Guest', label: 'Guest User' }
        ].map((o) => ({ ...o, css: this.chipClass(o.value === this.sendToType) }));
    }

    /** Lazily loaded the first time Community User is chosen, so Guest never pays for the query. */
    async handleSendToType(event) {
        const type = event.currentTarget.dataset.type;
        if (type === this.sendToType) {
            return;
        }
        this.sendToType = type;
        this.recipients = [];
        this.recipientDraft = '';
        this.selectedCommunityUserIds = [];
        this.communityDropdownOpen = false;
        if (type === 'Community' && !this.communityUsersLoaded) {
            try {
                this.communityUsers = await getCommunityUsers();
                this.communityUsersError = undefined;
            } catch (e) {
                this.communityUsersError = this.readError(e, 'Community users could not be loaded.');
            } finally {
                this.communityUsersLoaded = true;
            }
        }
    }

    // ---------------------------------------------------------------- community user dropdown

    get communityUserOptions() {
        return (this.communityUsers || []).map((u) => ({
            id: u.id,
            label: u.name ? `${u.name} (${u.email})` : u.email,
            css: this.selectedCommunityUserIds.includes(u.id)
                ? 'pf-gl-ms-option pf-is-selected'
                : 'pf-gl-ms-option',
            selected: this.selectedCommunityUserIds.includes(u.id)
        }));
    }

    /* Chips already show selected users, so the open dropdown only offers the rest - no duplicate rows. */
    get communityDropdownOptions() {
        return this.communityUserOptions.filter((u) => !u.selected);
    }

    get hasCommunityUsers() {
        return this.communityDropdownOptions.length > 0;
    }

    get noCommunityUsers() {
        return this.communityUsersLoaded && (this.communityUsers || []).length === 0;
    }

    get communityDropdownLabel() {
        const n = this.selectedCommunityUserIds.length;
        if (n === 0) {
            return 'Select community users';
        }
        return `${n} user${n > 1 ? 's' : ''} selected`;
    }

    get communityDropdownClass() {
        return this.communityDropdownOpen ? 'pf-gl-ms-panel pf-is-open' : 'pf-gl-ms-panel';
    }

    handleToggleCommunityDropdown() {
        this.communityDropdownOpen = !this.communityDropdownOpen;
    }

    handleSelectCommunityUser(event) {
        const id = event.currentTarget.dataset.id;
        const user = (this.communityUsers || []).find((u) => u.id === id);
        if (!user) {
            return;
        }
        const already = this.selectedCommunityUserIds.includes(id);
        this.selectedCommunityUserIds = already
            ? this.selectedCommunityUserIds.filter((x) => x !== id)
            : [...this.selectedCommunityUserIds, id];
        this.recipients = this.selectedCommunityUserIds
            .map((uid) => (this.communityUsers || []).find((u) => u.id === uid))
            .filter((u) => !!u)
            .map((u) => u.email);
    }

    handleRemoveCommunityUser(event) {
        event.stopPropagation();
        const id = event.currentTarget.dataset.id;
        this.selectedCommunityUserIds = this.selectedCommunityUserIds.filter((x) => x !== id);
        this.recipients = this.selectedCommunityUserIds
            .map((uid) => (this.communityUsers || []).find((u) => u.id === uid))
            .filter((u) => !!u)
            .map((u) => u.email);
    }

    // ---------------------------------------------------------------- message

    get messageHint() {
        const used = (this.message || '').length;
        return used ? `Shown above the pay button, ${used}/${MESSAGE_MAX}` : 'Optional. Shown above the pay button.';
    }

    // ---------------------------------------------------------------- buttons

    /*
     * Whether a button appears at all - the Payment Type step in the Configuration Hub, not
     * anything about this specific request. Separate from the cannotX getters below, which gate
     * whether an already-visible button can be pressed right now.
     */
    get showGenerateLink() {
        return this.paymentTypeFlags['Generate Link'] !== false;
    }
    get showCash() {
        return this.paymentTypeFlags.Cash !== false;
    }
    get showSchedule() {
        return this.paymentTypeFlags['Schedule Payment'] !== false;
    }
    get showRecurring() {
        return this.paymentTypeFlags['Recurring Payment'] !== false;
    }
    get showEmi() {
        return this.paymentTypeFlags.EMI !== false;
    }

    get cannotGenerate() {
        return this.busy || !this.hasAmount || !this.gatewayReady || (this.isCommunityType && !this.hasRecipients);
    }

    /* No gateway term, on purpose: notes changing hands need nothing to be reachable. */
    get cannotPayCash() {
        return this.busy || !this.hasAmount;
    }

    /* Opens a modal with its own amount field, so this button asks nothing of the page's own amount. */
    get cannotSchedule() {
        return this.busy;
    }

    /*
     * Its own getter rather than reusing cannotSchedule: both currently gate on nothing but busy,
     * but Schedule and Recurring open two different modals with two different submit conditions, and
     * a name that says "schedule" on the Recurring button read as a copy-paste rather than a choice.
     */
    get cannotEmi() {
        return this.busy;
    }

    get cannotRecurring() {
        return this.busy;
    }

    get generateLabel() {
        if (this.busy) {
            return 'Working…';
        }
        if (!this.hasAmount) {
            return 'Generate link';
        }
        const figure = this.money(Number(this.amount));
        return this.hasRecipients ? `Send ${figure} request` : `Generate ${figure} link`;
    }

    get cashLabel() {
        return this.hasAmount ? `Pay ${this.money(Number(this.amount))} in cash` : 'Pay cash';
    }

    /* Said under the buttons rather than over the card: it costs you one method, not the card. */
    get linkBlockedNote() {
        return this.gatewayReady || !this.context ? undefined : 'Cash still works without a gateway.';
    }

    get copyLabel() {
        return this.copied ? 'Copied' : 'Copy';
    }

    get amountLabel() {
        const a = this.result && this.result.amount;
        return a === undefined || a === null ? '' : Number(a).toFixed(2);
    }

    get expiryLabel() {
        if (!this.result) {
            return '';
        }
        if (!this.result.expiresOn) {
            return 'with no expiry';
        }
        return `expiring ${new Date(this.result.expiresOn).toLocaleString(undefined, {
            day: 'numeric',
            month: 'short',
            hour: 'numeric',
            minute: '2-digit'
        })}`;
    }

    // ---------------------------------------------------------------- transactions

    get transactionRows() {
        return (this.requests || []).map((r) => {
            const paid = !!r.paymentStatus;
            const status = paid ? r.paymentStatus : r.requestStatus;
            const dot = paid ? PAYMENT_DOT[status] : REQUEST_DOT[status];
            const remaining = paid ? Math.max(0, (Number(r.amount) || 0) - (Number(r.refundedAmount) || 0)) : 0;
            return {
                id: r.id,
                paymentId: r.paymentId,
                name: r.name || '—',
                status: status || 'Unknown',
                dotClass: `pf-gl-dot ${dot || 'pf-is-off'}`,
                note: this.describe(r, paid, status),
                amountText: paid ? this.money(remaining, r.currencyCode) : this.money(r.amount, r.currencyCode),
                originalAmount: r.amount,
                currencyCode: r.currencyCode,
                remaining,
                // A Captured or Partially Refunded payment with balance left to return may be refunded.
                canRefund: paid && (status === 'Captured' || status === 'Partially Refunded') && remaining > 0,
                expanded: this.expandedRowId === r.id,
                details: this.rowDetails(r, paid, status, remaining)
            };
        });
    }

    /**
     * transactionRows, narrowed by transactionSearch. Matched against every field a person
     * actually scans a row for - transaction number, payment ID, status and the amount, both
     * formatted ("$99.00") and bare ("99") since a search typed without the currency symbol is the
     * more likely one - rather than only the one or two fields a stricter filter might pick.
     */
    get filteredTransactionRows() {
        const term = this.transactionSearch.trim().toLowerCase();
        const rows = this.transactionRows;
        if (!term) {
            return rows;
        }
        return rows.filter((row) => {
            const haystack = [row.name, row.status, row.paymentId, row.amountText, row.originalAmount, row.note]
                .filter((v) => v !== undefined && v !== null)
                .join(' ')
                .toLowerCase();
            return haystack.includes(term);
        });
    }

    get hasFilteredTransactions() {
        return this.filteredTransactionRows.length > 0;
    }

    /** True once a search is narrowing an otherwise non-empty list down to nothing. */
    get showsNoSearchMatches() {
        return this.hasTransactions && !this.hasFilteredTransactions;
    }

    get transactionPageCount() {
        return Math.max(1, Math.ceil(this.filteredTransactionRows.length / TXN_PAGE_SIZE));
    }

    /*
     * Clamped here rather than reset everywhere the underlying list can change (a refresh, a new
     * search) - a page number a shorter list no longer has just falls back to the last real page
     * instead of rendering blank.
     */
    get currentTransactionPage() {
        return Math.min(this.transactionPage, this.transactionPageCount);
    }

    get pagedTransactionRows() {
        const start = (this.currentTransactionPage - 1) * TXN_PAGE_SIZE;
        return this.filteredTransactionRows.slice(start, start + TXN_PAGE_SIZE);
    }

    get showTransactionPager() {
        return this.filteredTransactionRows.length > TXN_PAGE_SIZE;
    }

    get transactionRangeText() {
        const total = this.filteredTransactionRows.length;
        const start = (this.currentTransactionPage - 1) * TXN_PAGE_SIZE + 1;
        const end = Math.min(this.currentTransactionPage * TXN_PAGE_SIZE, total);
        return `${start}–${end} of ${total}`;
    }

    get noPrevTransactionPage() {
        return this.currentTransactionPage <= 1;
    }

    get noNextTransactionPage() {
        return this.currentTransactionPage >= this.transactionPageCount;
    }

    handleTransactionSearch(event) {
        this.transactionSearch = event.target.value || '';
        this.transactionPage = 1;
    }

    handlePrevTransactionPage() {
        if (!this.noPrevTransactionPage) {
            this.transactionPage = this.currentTransactionPage - 1;
        }
    }

    handleNextTransactionPage() {
        if (!this.noNextTransactionPage) {
            this.transactionPage = this.currentTransactionPage + 1;
        }
    }

    /** Everything known about one row, shown when it is expanded. Omits fields the wrapper never sends. */
    rowDetails(r, paid, status, remaining) {
        const rows = [
            { label: 'Transaction No.', value: r.name || '—' },
            { label: 'Status', value: status || 'Unknown' },
            { label: 'Date', value: this.fullDate(r.processedDate || r.sentDate || r.createdDate) }
        ];
        if (r.methodType) {
            rows.push({ label: 'Method', value: r.methodType });
        }
        rows.push({ label: 'Amount', value: this.money(r.amount, r.currencyCode) });
        if (paid && Number(r.refundedAmount) > 0) {
            rows.push({ label: 'Refunded', value: this.money(r.refundedAmount, r.currencyCode) });
            rows.push({ label: 'Remaining', value: this.money(remaining, r.currencyCode) });
        }
        if (r.paymentId) {
            rows.push({ label: 'Payment ID', value: r.paymentId });
        }
        if (r.failureReason) {
            rows.push({ label: 'Failure reason', value: r.failureReason });
        }
        return rows;
    }

    handleToggleRow(event) {
        const id = event.currentTarget.dataset.id;
        this.expandedRowId = this.expandedRowId === id ? undefined : id;
    }

    /**
     * The one line under the request number: what happened to it, when, and how.
     *
     * A sentence rather than six columns. A record page sidebar cannot hold a table without
     * scrolling it sideways, and "Paid 28 Aug, credit card" is the whole of what the columns said.
     */
    describe(r, paid, status) {
        const when = this.shortDate(r.processedDate || r.sentDate || r.createdDate);
        if (!paid) {
            if (status === 'Draft') {
                return `Drafted ${when}, not sent`;
            }
            if (status === 'Scheduled') {
                // dueDate carries the scheduled moment's date - the wrapper has no time-of-day field,
                // so the sentence promises a day, which is what a person scans this list looking for.
                return `Scheduled for ${this.shortDate(r.dueDate)}`;
            }
            if (status === 'Expired') {
                return `Expired, raised ${when}`;
            }
            if (status === 'Cancelled') {
                return `Cancelled, raised ${when}`;
            }
            return `Sent ${when}, no payment yet`;
        }

        const method = r.methodType ? `, ${r.methodType.toLowerCase()}` : '';
        const refunded = Number(r.refundedAmount) || 0;
        // The original paid amount only needs stating once it no longer matches the figure shown
        // on the row (which becomes the remaining balance the moment anything is refunded).
        const paidAmount = this.money(r.amount, r.currencyCode);
        if (status === 'Refunded') {
            return `Refunded ${when}${method} (${paidAmount})`;
        }
        if (status === 'Partially Refunded') {
            return `Paid ${when}${method} (${paidAmount}) · ${this.money(refunded, r.currencyCode)} refunded`;
        }
        if (status === 'Failed') {
            // The gateway's own words when there are any, because "Failed" alone tells nobody
            // whether to retry the card or chase the customer.
            return r.failureReason ? `Failed ${when} — ${r.failureReason}` : `Failed ${when}`;
        }
        if (status === 'Captured') {
            return `Paid ${when}${method}`;
        }
        return `${status} ${when}${method}`;
    }

    get transactionCount() {
        return (this.requests || []).length;
    }

    get hasTransactions() {
        return this.transactionCount > 0;
    }

    /** The settled rows, in one place, since both banner getters below need exactly this set. */
    get settledRequests() {
        return (this.requests || []).filter((r) => SETTLED_STATUSES.has(r.paymentStatus));
    }

    get collectedLabel() {
        const settled = this.settledRequests;
        if (!settled.length) {
            return 'Collected';
        }
        /*
         * Named by the month the most recent payment landed in rather than by today's month. On the
         * 1st of a month those differ, and a banner reading "Collected in October, $0.00" over a
         * list of September payments is worse than saying nothing.
         */
        const latest = settled.map((r) => new Date(r.processedDate || r.createdDate)).sort((a, b) => b - a)[0];
        return `Collected in ${latest.toLocaleDateString(undefined, { month: 'long' })}`;
    }

    /**
     * Net of refunds, counting only the statuses where money moved. Mixed currencies drop the
     * figure rather than adding unlike numbers together - a total that is wrong is worse than none.
     */
    get collectedValue() {
        const settled = this.settledRequests;
        if (!settled.length) {
            return this.money(0);
        }
        const currencies = new Set(settled.map((r) => r.currencyCode || 'USD'));
        if (currencies.size > 1) {
            return `${settled.length} payments, mixed currencies`;
        }
        const net = settled.reduce((sum, r) => sum + (Number(r.amount) || 0) - (Number(r.refundedAmount) || 0), 0);
        return this.money(net, settled[0].currencyCode);
    }

    get transactionSummary() {
        const rows = this.requests || [];
        if (!rows.length) {
            return 'No requests yet';
        }
        /*
         * A capped list that does not say it is capped reads as the whole story. Saying so when the
         * count lands exactly on the cap over-reports by one case - fifty requests and no more -
         * and the sentence is still true then, which is the trade worth making.
         */
        const cap = rows.length >= ROW_CAP ? ' (most recent 50)' : '';
        return `${rows.length} request${rows.length === 1 ? '' : 's'}${cap}`;
    }

    get refreshLabel() {
        return this.refreshing ? 'Refreshing…' : 'Refresh';
    }

    // ---------------------------------------------------------------- refund modal

    get showRefundModal() {
        return !!this.refundRow;
    }

    get refundOriginalText() {
        return this.refundRow ? this.money(this.refundRow.originalAmount, this.refundRow.currencyCode) : '';
    }

    get refundRemainingText() {
        return this.refundRow ? this.money(this.refundRow.remaining, this.refundRow.currencyCode) : '';
    }

    get refundReasonOptions() {
        return REFUND_REASONS.map((value) => ({ value, label: value }));
    }

    get cannotProcessRefund() {
        if (this.refundBusy || !this.refundRow) {
            return true;
        }
        const amount = Number(this.refundAmount);
        return !(amount > 0) || amount > this.refundRow.remaining;
    }

    get processRefundLabel() {
        if (this.refundBusy) {
            return 'Processing…';
        }
        const amount = Number(this.refundAmount);
        return amount > 0 ? `Refund ${this.money(amount, this.refundRow && this.refundRow.currencyCode)}` : 'Process Refund';
    }

    // ---------------------------------------------------------------- schedule payment modal

    get scheduleMinLeadMinutes() {
        return SCHEDULE_MIN_LEAD_MINUTES;
    }

    get cannotSubmitSchedule() {
        if (this.scheduleBusy) {
            return true;
        }
        return !(Number(this.scheduleAmount) > 0) || !this.scheduleWhen || !this.isValidEmail(this.scheduleEmail);
    }

    get scheduleSubmitLabel() {
        if (this.scheduleBusy) {
            return 'Scheduling…';
        }
        const amount = Number(this.scheduleAmount);
        return amount > 0 ? `Schedule ${this.money(amount)}` : 'Schedule';
    }

    // ---------------------------------------------------------------- recurring payment modal

    get recurringFrequencyOptions() {
        return [
            { value: 'Monthly', label: 'Monthly' },
            { value: 'Half-Yearly', label: 'Half-Yearly' },
            { value: 'Yearly', label: 'Yearly' }
        ].map((f) => ({ ...f, css: this.chipClass(f.value === this.recurringFrequency) }));
    }

    /**
     * Which audience the checkout link is built for. Community sends the payer through the
     * GatewayForce-hosted site (audience=community, requires the payer to sign in); Guest keeps
     * emailing Stripe's own hosted Checkout URL directly, exactly as this modal always has.
     */
    get recurringSendToTypeOptions() {
        return [
            { value: 'Guest', label: 'Guest User' },
            { value: 'Community', label: 'Community User' }
        ].map((o) => ({ ...o, css: this.chipClass(o.value === this.recurringSendToType) }));
    }

    get isRecurringCommunity() {
        return this.recurringSendToType === 'Community';
    }

    get isRecurringGuest() {
        return this.recurringSendToType !== 'Community';
    }

    /** The same users Generate Link offers, single-select: one subscription bills one payer. */
    get recurringCommunityOptions() {
        return (this.communityUsers || []).map((u) => ({
            id: u.id,
            label: u.name ? `${u.name} (${u.email})` : u.email,
            css:
                u.id === this.recurringCommunityUserId
                    ? 'pf-gl-ms-option pf-is-selected'
                    : 'pf-gl-ms-option',
            selected: u.id === this.recurringCommunityUserId
        }));
    }

    get recurringDropdownOptions() {
        return this.recurringCommunityOptions.filter((u) => !u.selected);
    }

    get hasRecurringCommunityUsers() {
        return this.recurringDropdownOptions.length > 0;
    }

    get noRecurringCommunityUsers() {
        return this.communityUsersLoaded && (this.communityUsers || []).length === 0;
    }

    get recurringDropdownLabel() {
        const chosen = (this.communityUsers || []).find((u) => u.id === this.recurringCommunityUserId);
        if (!chosen) {
            return 'Select a community user';
        }
        return chosen.name ? `${chosen.name} (${chosen.email})` : chosen.email;
    }

    get recurringDropdownClass() {
        return this.recurringDropdownOpen ? 'pf-gl-ms-panel pf-is-open' : 'pf-gl-ms-panel';
    }

    get cannotSubmitRecurring() {
        if (this.recurringBusy) {
            return true;
        }
        // Community has no free-text address to validate: the picker either named a user or it did not.
        if (this.isRecurringCommunity && !this.recurringCommunityUserId) {
            return true;
        }
        return !(Number(this.recurringAmount) > 0) || !this.recurringFrequency || !this.isValidEmail(this.recurringEmail);
    }

    get recurringSubmitLabel() {
        if (this.recurringBusy) {
            return 'Setting up…';
        }
        const amount = Number(this.recurringAmount);
        return amount > 0 ? `Set up ${this.money(amount)} recurring` : 'Set up recurring payment';
    }

    // ---------------------------------------------------------------- EMI modal

    /**
     * THE ORDER THE MODAL REVEALS ITSELF IN
     *   The kind of plan first, then what that kind needs, then the breakdown. With Interest needs
     *   a rate and a tenure and shows them together, because they are one decision - a rate means
     *   nothing without the term it runs over. No Cost has no rate to ask for and asks for the
     *   tenure alone.
     */
    get emiModeOptions() {
        return [
            { value: 'interest', label: 'With Interest' },
            { value: 'nocost', label: 'No Cost' }
        ].map((o) => ({ ...o, css: this.chipClass(o.value === this.emiMode) }));
    }

    get isEmiWithInterest() {
        return this.emiMode === 'interest';
    }

    get isEmiNoCost() {
        return this.emiMode === 'nocost';
    }

    /** Derived rather than stored: the mode is the single statement of what kind of plan this is. */
    get emiNoCost() {
        return this.emiMode === 'nocost';
    }

    get emiRateNumber() {
        const raw = String(this.emiRate || '').trim();
        if (raw === '') {
            return NaN;
        }
        return Number(raw);
    }

    get hasEmiRate() {
        const rate = this.emiRateNumber;
        return Number.isFinite(rate) && rate >= 0 && rate <= EMI_MAX_RATE;
    }

    /** True once the modal has everything the chosen kind of plan needs to be quoted. */
    get showEmiMonths() {
        return this.isEmiNoCost || this.isEmiWithInterest;
    }

    get emiRateHint() {
        const raw = String(this.emiRate || '').trim();
        if (raw === '') {
            return 'Annual rate, in percent. Charged monthly at a twelfth of it.';
        }
        return this.hasEmiRate
            ? 'Annual rate. Charged monthly at a twelfth of it.'
            : `Enter a rate between 0 and ${EMI_MAX_RATE}%.`;
    }

    /**
     * The select's own value, as a string.
     *
     * emiMonths is a number because everything downstream does arithmetic with it, and an <option>
     * value is always a string - bound directly they never match, and the select falls back to
     * showing its placeholder while a tenure is genuinely chosen.
     */
    get emiMonthsValue() {
        return this.emiMonths ? String(this.emiMonths) : '';
    }

    get emiMonthOptions() {
        return EMI_TENURES.map((m) => ({
            value: String(m),
            label: `${m} months`,
            selected: m === this.emiMonths
        }));
    }

    get emiAmountNumber() {
        return Number(this.emiAmount);
    }

    /**
     * The quoted plan, computed here so the adviser sees it before raising anything.
     *
     * Deliberately the same arithmetic as PayForceEmiCalculator, which is the copy that gets
     * stored and is therefore the one that counts: rounded down to the cent each month so the
     * drift is owed rather than overpaid, with the last instalment carrying it. The two are held
     * to the same worked examples by PayForceEmiCalculatorTest.
     */
    get emiPlan() {
        const principal = this.emiAmountNumber;
        const months = this.emiMonths;
        if (!(principal > 0) || !months || !this.emiMode) {
            return undefined;
        }
        // With Interest cannot be quoted until the rate is one; No Cost has none to wait for.
        if (this.isEmiWithInterest && !this.hasEmiRate) {
            return undefined;
        }
        const rate = this.emiNoCost ? 0 : this.emiRateNumber;
        if (!Number.isFinite(rate)) {
            return undefined;
        }

        let total;
        if (rate === 0) {
            total = this.round2(principal);
        } else {
            const monthlyRate = rate / 12 / 100;
            const growth = Math.pow(1 + monthlyRate, months);
            total = this.round2(((principal * monthlyRate * growth) / (growth - 1)) * months);
        }
        const monthly = Math.floor((total / months) * 100) / 100;
        return {
            months,
            monthly,
            finalAmount: this.round2(total - monthly * (months - 1)),
            total,
            interest: this.round2(total - this.round2(principal))
        };
    }

    get hasEmiPlan() {
        return Boolean(this.emiPlan);
    }

    /** The breakdown, as rows, so the template stays a list rather than five near-identical blocks. */
    get emiPlanRows() {
        const plan = this.emiPlan;
        if (!plan) {
            return [];
        }
        const rows = [
            {
                key: 'monthly',
                label: `Monthly instalment \u00d7 ${plan.months - 1}`,
                value: this.money(plan.monthly),
                css: 'pf-gl-emi-row'
            },
            { key: 'final', label: 'Final instalment', value: this.money(plan.finalAmount), css: 'pf-gl-emi-row' },
            {
                key: 'principal',
                label: 'Amount',
                value: this.money(this.round2(this.emiAmountNumber)),
                css: 'pf-gl-emi-row'
            },
            {
                key: 'interest',
                label: this.emiNoCost ? 'Interest (No-Cost EMI)' : `Interest at ${this.emiRateNumber}% a year`,
                value: this.money(plan.interest),
                css: 'pf-gl-emi-row'
            },
            {
                key: 'total',
                label: 'Total payable',
                value: this.money(plan.total),
                css: 'pf-gl-emi-row pf-is-total'
            }
        ];
        /*
         * A one-month plan would make "x 0" of the line above, but the shortest tenure on offer is
         * three, so the only way here is a tenure this component does not offer. Guarded anyway
         * rather than rendered as nonsense.
         */
        return plan.months > 1 ? rows : rows.filter((r) => r.key !== 'monthly');
    }

    /**
     * Stated where the figures are, because it is the one thing about them that is not obvious:
     * the link is raised for the total payable, not for the amount typed at the top.
     */
    get emiRaisedForNote() {
        const plan = this.emiPlan;
        if (!plan) {
            return '';
        }
        return `The link is raised for the total payable, ${this.money(plan.total)}. The payer settles it in one payment and sees this plan at checkout.`;
    }

    // ------------------------------------------------ EMI recipient
    //
    // No audience choice at all: an EMI plan is only ever raised for a Community user. A Guest is
    // never asked to sign in, so nothing on their side carries a plan from one instalment to the
    // next, or proves the person paying the third is the one who was quoted the first.

    get emiCommunityOptions() {
        return (this.communityUsers || []).map((u) => ({
            id: u.id,
            label: u.name ? `${u.name} (${u.email})` : u.email,
            css: u.id === this.emiCommunityUserId ? 'pf-gl-ms-option pf-is-selected' : 'pf-gl-ms-option',
            selected: u.id === this.emiCommunityUserId
        }));
    }

    get emiDropdownOptions() {
        return this.emiCommunityOptions.filter((u) => !u.selected);
    }

    get hasEmiCommunityUsers() {
        return this.emiDropdownOptions.length > 0;
    }

    get noEmiCommunityUsers() {
        return this.communityUsersLoaded && (this.communityUsers || []).length === 0;
    }

    get emiDropdownLabel() {
        const chosen = (this.communityUsers || []).find((u) => u.id === this.emiCommunityUserId);
        if (!chosen) {
            return 'Select a community user';
        }
        return chosen.name ? `${chosen.name} (${chosen.email})` : chosen.email;
    }

    get emiDropdownClass() {
        return this.emiDropdownOpen ? 'pf-gl-ms-panel pf-is-open' : 'pf-gl-ms-panel';
    }

    get cannotSubmitEmi() {
        if (this.emiBusy || this.emiResult) {
            return true;
        }
        if (!(this.emiAmountNumber > 0) || !this.emiMode || !this.emiMonths || !this.hasEmiPlan) {
            return true;
        }
        // The link is only openable by the account behind the payer, so one has to be named.
        return !this.emiCommunityUserId;
    }

    get emiSubmitLabel() {
        if (this.emiBusy) {
            return 'Raising...';
        }
        const plan = this.emiPlan;
        return plan ? `Generate ${plan.months}-month EMI link` : 'Generate EMI link';
    }

    get emiCopyLabel() {
        return this.emiCopied ? 'Copied' : 'Copy';
    }

    // ------------------------------------------------ EMI handlers

    async handleOpenEmi() {
        this.showEmiModal = true;
        this.emiAmount = this.hasAmount ? Number(this.amount).toFixed(2) : '';
        this.emiRate = '';
        this.emiMode = undefined;
        this.emiMonths = undefined;
        this.emiDescription = this.message || '';
        this.emiEmail = '';
        this.emiCommunityUserId = undefined;
        this.emiDropdownOpen = false;
        this.emiError = undefined;
        this.emiResult = undefined;
        this.emiCopied = false;
        this.lockBodyScroll();

        // Loaded on open rather than on a toggle: there is no longer a choice that would trigger
        // one, and the picker is the only way to name a recipient.
        if (!this.communityUsersLoaded) {
            try {
                this.communityUsers = await getCommunityUsers();
                this.communityUsersError = undefined;
            } catch (e) {
                this.communityUsersError = this.readError(e, 'Community users could not be loaded.');
            } finally {
                this.communityUsersLoaded = true;
            }
        }
    }

    handleCloseEmi() {
        if (this.emiBusy) {
            return;
        }
        this.showEmiModal = false;
        this.emiDropdownOpen = false;
        this.emiError = undefined;
        this.unlockBodyScroll();
    }

    handleEmiAmount(event) {
        this.emiAmount = event.target.value;
    }

    handleEmiRate(event) {
        // The tenure is kept: it is still the tenure they want, and the figures recompute under it.
        this.emiRate = event.target.value;
    }

    handleEmiMode(event) {
        const mode = event.currentTarget.dataset.mode;
        if (mode === this.emiMode) {
            return;
        }
        this.emiMode = mode;
        /*
         * The rate is withdrawn on the way into No Cost rather than ignored: a number left sitting
         * next to "no interest" states two different things about one plan. Kept on the way back,
         * because it is the number they had already decided on.
         */
        if (mode === 'nocost') {
            this.emiRate = '';
        }
    }

    handleEmiMonths(event) {
        const chosen = Number(event.target.value);
        this.emiMonths = chosen > 0 ? chosen : undefined;
    }

    handleEmiDescription(event) {
        this.emiDescription = event.target.value;
    }

    handleToggleEmiDropdown() {
        this.emiDropdownOpen = !this.emiDropdownOpen;
    }

    handleSelectEmiCommunityUser(event) {
        const id = event.currentTarget.dataset.id;
        const user = (this.communityUsers || []).find((u) => u.id === id);
        if (!user) {
            return;
        }
        this.emiCommunityUserId = id;
        this.emiEmail = user.email;
        this.emiDropdownOpen = false;
    }

    async handleSubmitEmi() {
        if (!this.emiMode) {
            this.emiError = 'Choose With Interest or No Cost.';
            return;
        }
        if (!this.emiMonths) {
            this.emiError = 'Choose how many months the payer has to repay.';
            return;
        }
        if (!this.emiCommunityUserId) {
            this.emiError = 'Choose the Community user this payment is for.';
            return;
        }

        // The picked user's own address, which is also what resolves the account the link is
        // shared to - see PayForceLinkService.payerAccountFor.
        const recipients = this.isValidEmail(this.emiEmail) ? [this.emiEmail.trim()] : [];

        this.emiBusy = true;
        this.emiError = undefined;
        try {
            this.emiResult = await generateEmiLink({
                recordId: this.recordId,
                amount: this.emiAmountNumber,
                currencyCode: this.currencyCode,
                validDays: Number(this.days),
                recipients,
                message: this.emiDescription,
                sendToType: 'Community',
                months: this.emiMonths,
                annualRate: this.emiNoCost ? 0 : this.emiRateNumber,
                noCost: this.emiNoCost
            });
            this.dispatchEvent(
                new ShowToastEvent({
                    title: 'EMI link raised',
                    message: `Raised for ${this.money(this.emiPlan.total)} - ${this.emiMonths} instalments of ${this.money(this.emiPlan.monthly)}.` +
                        (this.emiResult && this.emiResult.deliveryNote ? ` ${this.emiResult.deliveryNote}` : ''),
                    variant: 'success'
                })
            );
            this.refreshTransactions();
        } catch (e) {
            this.emiError = this.readError(e, 'Something went wrong raising the EMI link.');
        } finally {
            this.emiBusy = false;
        }
    }

    handleEmiSelectUrl(event) {
        event.target.select();
    }

    /** Its own handler, and its own class, so it cannot pick up the Generate Link form's box. */
    handleEmiCopy() {
        const box = this.template.querySelector('.pf-gl-emi-url input');
        if (!box) {
            return;
        }
        box.select();
        const done = () => {
            this.emiCopied = true;
            setTimeout(() => {
                this.emiCopied = false;
            }, 2000);
        };
        if (navigator.clipboard && navigator.clipboard.writeText) {
            navigator.clipboard.writeText(box.value).then(done, () => {
                document.execCommand('copy');
                done();
            });
        } else {
            document.execCommand('copy');
            done();
        }
    }

    /** Two decimal places, the way the stored figures are rounded. */
    round2(value) {
        return Math.round((Number(value) + Number.EPSILON) * 100) / 100;
    }

    // ---------------------------------------------------------------- pay cash confirmation modal

    get cashConfirmAmountText() {
        return this.hasAmount ? this.money(Number(this.amount)) : this.money(0);
    }

    get cashConfirmSubmitLabel() {
        return this.busy ? 'Recording…' : `Confirm ${this.cashConfirmAmountText} cash`;
    }

    // ---------------------------------------------------------------- handlers

    handleTab(event) {
        const tab = event.currentTarget.dataset.tab;
        if (tab === this.activeTab) {
            return;
        }
        this.activeTab = tab;
        if (tab === TAB_TRANSACTIONS) {
            // Payments land here from the payer's browser, not this one. Opening the tab is the
            // only reliable signal that somebody wants the current answer.
            this.refreshTransactions();
        }
    }

    handleRefresh() {
        this.refreshTransactions();
    }

    async refreshTransactions() {
        if (this.refreshing || !this._wiredRequests) {
            return;
        }
        this.refreshing = true;
        try {
            await refreshApex(this._wiredRequests);
        } catch (e) {
            this.transactionsError = this.readError(e, 'Something went wrong loading transactions.');
        } finally {
            this.refreshing = false;
        }
    }

    handleOpenRefund(event) {
        // The Refund button sits inside the now-clickable row - stop it from also toggling detail.
        event.stopPropagation();
        const paymentId = event.currentTarget.dataset.paymentId;
        const row = this.transactionRows.find((r) => r.paymentId === paymentId);
        if (!row) {
            return;
        }
        this.refundRow = row;
        this.refundAmount = row.remaining.toFixed(2);
        this.refundReason = '';
        this.refundError = undefined;
        this.lockBodyScroll();
    }

    handleCloseRefund() {
        if (this.refundBusy) {
            return;
        }
        this.refundRow = undefined;
        this.refundAmount = '';
        this.refundReason = '';
        this.refundError = undefined;
        this.unlockBodyScroll();
    }

    handleRefundAmount(event) {
        this.refundAmount = event.target.value;
    }

    handleRefundReason(event) {
        this.refundReason = event.target.value;
    }

    async handleProcessRefund() {
        const row = this.refundRow;
        if (!row) {
            return;
        }
        this.refundBusy = true;
        this.refundError = undefined;
        try {
            const result = await refundPayment({
                paymentId: row.paymentId,
                refundAmount: Number(this.refundAmount),
                reasonCode: this.refundReason || null
            });
            if (result.status === 'Processed') {
                this.dispatchEvent(
                    new ShowToastEvent({
                        title: 'Refund processed',
                        message: `${this.money(Number(this.refundAmount), row.currencyCode)} refunded on ${row.name}.`,
                        variant: 'success'
                    })
                );
                // Must clear the busy flag before closing - handleCloseRefund refuses to close
                // while a refund is still in flight, and it is still flagged busy at this point.
                this.refundBusy = false;
                this.handleCloseRefund();
                this.refreshTransactions();
            } else {
                // A gateway decline is a normal outcome, not an error - see PayForceRefundController.
                // The payment balance is untouched, so the same modal can be retried or cancelled.
                this.refundError = `${result.failureReason || 'The gateway declined this refund.'} The payment is unchanged and this can be tried again.`;
            }
        } catch (e) {
            this.refundError = this.readError(e, 'Something went wrong processing the refund.');
        } finally {
            this.refundBusy = false;
        }
    }

    /** Opens the Recurring Payment modal - its own amount, frequency and email, not the Schedule flow's. */
    handleRecurring() {
        this.showRecurringModal = true;
        // The page's own amount, if there is one, is a reasonable starting point - same convention
        // handleOpenSchedule uses.
        this.recurringAmount = this.hasAmount ? Number(this.amount).toFixed(2) : '';
        this.recurringFrequency = '';
        this.recurringDescription = this.message || '';
        this.recurringEmail = '';
        this.recurringSendToType = 'Guest';
        this.recurringCommunityUserId = undefined;
        this.recurringDropdownOpen = false;
        this.recurringError = undefined;
        this.lockBodyScroll();
    }

    handleCloseRecurring() {
        if (this.recurringBusy) {
            return;
        }
        this.showRecurringModal = false;
        this.recurringAmount = '';
        this.recurringFrequency = '';
        this.recurringDescription = '';
        this.recurringEmail = '';
        this.recurringSendToType = 'Guest';
        this.recurringCommunityUserId = undefined;
        this.recurringDropdownOpen = false;
        this.recurringError = undefined;
        this.unlockBodyScroll();
    }

    handleRecurringAmount(event) {
        this.recurringAmount = event.target.value;
    }

    handleRecurringFrequency(event) {
        this.recurringFrequency = event.currentTarget.dataset.frequency;
    }

    /**
     * Lazily loads the Community user list the first time it is needed, exactly as handleSendToType
     * does for the Generate Link form - and shares the cached list with it, which is only the list,
     * never the selection.
     */
    async handleRecurringSendToType(event) {
        const type = event.currentTarget.dataset.type;
        if (type === this.recurringSendToType) {
            return;
        }
        this.recurringSendToType = type;
        // The two audiences never share a recipient: a typed address is not a Community user, and a
        // picked user's address has no meaning once the link is going out as Guest.
        this.recurringEmail = '';
        this.recurringCommunityUserId = undefined;
        this.recurringDropdownOpen = false;
        if (type === 'Community' && !this.communityUsersLoaded) {
            try {
                this.communityUsers = await getCommunityUsers();
                this.communityUsersError = undefined;
            } catch (e) {
                this.communityUsersError = this.readError(e, 'Community users could not be loaded.');
            } finally {
                this.communityUsersLoaded = true;
            }
        }
    }

    handleToggleRecurringDropdown() {
        this.recurringDropdownOpen = !this.recurringDropdownOpen;
    }

    handleSelectRecurringCommunityUser(event) {
        const id = event.currentTarget.dataset.id;
        const user = (this.communityUsers || []).find((u) => u.id === id);
        if (!user) {
            return;
        }
        this.recurringCommunityUserId = id;
        // Their own address, not the username they sign in with: this is what the checkout link is
        // emailed to, what Stripe bills, and what startRecurringPayment resolves the account from.
        this.recurringEmail = user.email;
        this.recurringDropdownOpen = false;
    }

    handleRecurringDescription(event) {
        this.recurringDescription = event.target.value;
    }

    handleRecurringEmail(event) {
        this.recurringEmail = event.target.value;
    }

    async handleSubmitRecurring() {
        if (!this.recurringFrequency) {
            this.recurringError = 'Choose a billing frequency.';
            return;
        }
        if (this.isRecurringCommunity && !this.recurringCommunityUserId) {
            this.recurringError = 'Choose the Community user this payment is for.';
            return;
        }
        if (!this.isValidEmail(this.recurringEmail)) {
            this.recurringError = 'Enter a valid email address.';
            return;
        }

        this.recurringBusy = true;
        this.recurringError = undefined;
        try {
            const result = await startRecurringPayment({
                recordId: this.recordId,
                amount: Number(this.recurringAmount),
                currencyCode: this.currencyCode,
                frequency: this.recurringFrequency,
                description: this.recurringDescription,
                email: this.recurringEmail,
                sendToType: this.recurringSendToType
            });
            const figure = this.money(Number(this.recurringAmount));
            const cadence = this.recurringFrequency.toLowerCase();
            const note = result && result.deliveryNote ? ` ${result.deliveryNote}` : '';
            this.dispatchEvent(
                new ShowToastEvent({
                    title: 'Recurring payment set up',
                    message: `A Stripe checkout link to start ${figure} billed ${cadence} was sent to ${this.recurringEmail}.${note}`,
                    variant: 'success'
                })
            );
            // Must clear the busy flag before closing - handleCloseRecurring refuses to close while
            // still in flight, and it is still flagged busy at this point.
            this.recurringBusy = false;
            this.handleCloseRecurring();
            this.refreshTransactions();
        } catch (e) {
            this.recurringError = this.readError(e, 'Something went wrong setting up the recurring payment.');
        } finally {
            this.recurringBusy = false;
        }
    }

    // Prevents the record page underneath from scrolling while a modal is open, so the modal
    // (now centred within the scrim rather than pinned to the viewport) doesn't drift out of
    // view as the background content moves.
    lockBodyScroll() {
        if (typeof document !== 'undefined' && document.body) {
            document.body.style.overflow = 'hidden';
        }
    }

    unlockBodyScroll() {
        if (typeof document !== 'undefined' && document.body) {
            document.body.style.overflow = '';
        }
    }

    // The dialog box sits inside the clickable backdrop now (needed so CSS can centre it as a
    // flex child); this stops a click inside the dialog from bubbling up and closing it.
    stopModalClick(event) {
        event.stopPropagation();
    }

    handleOpenSchedule() {
        this.showScheduleModal = true;
        // The page's own amount, if there is one, is a reasonable starting point - still a field in
        // the modal, still editable, just not started blank when a figure is already in view.
        this.scheduleAmount = this.hasAmount ? Number(this.amount).toFixed(2) : '';
        this.scheduleWhen = this.defaultScheduleWhen();
        this.scheduleDescription = this.message || '';
        this.scheduleEmail = '';
        this.scheduleError = undefined;
        this.lockBodyScroll();
    }

    handleCloseSchedule() {
        if (this.scheduleBusy) {
            return;
        }
        this.showScheduleModal = false;
        this.scheduleAmount = '';
        this.scheduleWhen = '';
        this.scheduleDescription = '';
        this.scheduleEmail = '';
        this.scheduleError = undefined;
        this.unlockBodyScroll();
    }

    handleScheduleAmount(event) {
        this.scheduleAmount = event.target.value;
    }

    handleScheduleWhen(event) {
        this.scheduleWhen = event.target.value;
    }

    handleScheduleDescription(event) {
        this.scheduleDescription = event.target.value;
    }

    handleScheduleEmail(event) {
        this.scheduleEmail = event.target.value;
    }

    async handleSchedulePayment() {
        const when = this.parseScheduleWhen(this.scheduleWhen);
        if (!when) {
            this.scheduleError = 'Choose a valid date and time.';
            return;
        }
        if (!this.isValidEmail(this.scheduleEmail)) {
            this.scheduleError = 'Enter a valid email address.';
            return;
        }

        this.scheduleBusy = true;
        this.scheduleError = undefined;
        try {
            const result = await schedulePayment({
                recordId: this.recordId,
                amount: Number(this.scheduleAmount),
                currencyCode: this.currencyCode,
                scheduledFor: when.toISOString(),
                description: this.scheduleDescription,
                email: this.scheduleEmail
            });
            if (result && result.state === 'SUCCESS') {
                this.dispatchEvent(
                    new ShowToastEvent({
                        title: 'Payment scheduled',
                        message: 'The payment link will be emailed to ' + this.scheduleEmail + ' when it is sent.',
                        variant: 'success'
                    })
                );
            }
            // Must clear the busy flag before closing - handleCloseSchedule refuses to close
            // while scheduling is still in flight, and it is still flagged busy at this point.
            this.scheduleBusy = false;
            this.handleCloseSchedule();
            this.refreshTransactions();
        } catch (e) {
            this.scheduleError = this.readError(e, 'Something went wrong scheduling the payment.');
        } finally {
            this.scheduleBusy = false;
        }
    }

    isValidEmail(value) {
        return /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(value || '');
    }

    /** Tomorrow, at the next full hour - a starting point nobody has to type out from scratch. */
    defaultScheduleWhen() {
        const d = new Date();
        d.setDate(d.getDate() + 1);
        d.setHours(d.getHours() + 1, 0, 0, 0);
        const pad = (n) => String(n).padStart(2, '0');
        return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}T${pad(d.getHours())}:${pad(d.getMinutes())}`;
    }

    /**
     * The <input type="datetime-local"> value has no timezone of its own - the browser hands back
     * the wall-clock string the user typed. new Date(...) reads that as the browser's own local
     * time, which is what the person picking it meant, and toISOString() downstream carries that
     * exact instant to Apex rather than a string Apex would have to guess a timezone for.
     */
    parseScheduleWhen(value) {
        if (!value) {
            return null;
        }
        const d = new Date(value);
        return Number.isNaN(d.getTime()) ? null : d;
    }

    handleAmount(event) {
        this.amount = event.target.value;
    }

    handleQuickAmount(event) {
        this.amount = event.currentTarget.dataset.amount;
    }

    handleDays(event) {
        this.days = event.currentTarget.dataset.days;
    }

    handleMessage(event) {
        this.message = event.target.value;
    }

    // ---------------------------------------------------------------- recipient tokens

    handleRecipientDraft(event) {
        this.recipientDraft = event.target.value;
    }

    /**
     * Enter and the separators people already type commit an address; Backspace on an empty box
     * takes the last one back.
     *
     * Committing on separators rather than only on Enter is what makes a pasted list behave: the
     * commas already between the addresses do the work without being explained.
     */
    handleRecipientKey(event) {
        if (event.key === 'Enter' || event.key === ',' || event.key === ';' || event.key === 'Tab') {
            if ((this.recipientDraft || '').trim()) {
                event.preventDefault();
                this.commitRecipients();
            }
            return;
        }
        if (event.key === 'Backspace' && !this.recipientDraft && this.recipients.length) {
            this.recipients = this.recipients.slice(0, -1);
        }
    }

    /* Whatever is half-typed when focus leaves still counts. Losing it silently is the bug. */
    handleRecipientBlur() {
        this.commitRecipients();
    }

    commitRecipients() {
        const parts = (this.recipientDraft || '')
            .split(/[,;\s]+/)
            .map((r) => r.trim())
            .filter((r) => r.length > 0);
        if (parts.length) {
            const merged = [...this.recipients];
            parts.forEach((p) => {
                if (!merged.includes(p)) {
                    merged.push(p);
                }
            });
            this.recipients = merged;
        }
        this.recipientDraft = '';
    }

    handleRemoveRecipient(event) {
        // The × sits inside the clickable token strip, so this must not also focus the input.
        event.stopPropagation();
        const value = event.currentTarget.dataset.value;
        this.recipients = this.recipients.filter((r) => r !== value);
    }

    handleFocusRecipient() {
        const box = this.template.querySelector('.pf-gl-token-input');
        if (box) {
            box.focus();
        }
    }

    // ---------------------------------------------------------------- actions

    async handleGenerate() {
        // Anything still half-typed in the recipient box counts as a recipient.
        this.commitRecipients();
        this.busy = true;
        this.error = undefined;
        try {
            this.result = await generateLink({
                recordId: this.recordId,
                amount: Number(this.amount),
                currencyCode: this.currencyCode,
                // Zero is the "No limit" sentinel the service reads as no expiry, rather than as a
                // caller who chose nothing and gets the default window.
                validDays: Number(this.days),
                recipients: [...this.recipients],
                message: this.message,
                sendToType: this.sendToType
            });
            // The link just created a Payment_Request__c. The tab lists requests, so it is now one
            // row out of date until something tells it otherwise.
            this.refreshTransactions();
        } catch (e) {
            this.error = this.readError(e);
        } finally {
            this.busy = false;
        }
    }

    /** Opens the confirmation modal - the amount is stated there rather than armed on the button. */
    handleOpenCashConfirm() {
        this.showCashModal = true;
        this.cashConfirmError = undefined;
        this.lockBodyScroll();
    }

    handleCloseCashConfirm() {
        if (this.busy) {
            return;
        }
        this.showCashModal = false;
        this.cashConfirmError = undefined;
        this.unlockBodyScroll();
    }

    async handleConfirmCash() {
        this.busy = true;
        this.cashConfirmError = undefined;
        this.error = undefined;
        try {
            const paid = await recordCashPayment({
                recordId: this.recordId,
                amount: Number(this.amount),
                currencyCode: this.currencyCode,
                note: this.message
            });
            this.cashResult = {
                headline: `${this.money(paid.amount, paid.currencyCode)} recorded in cash`,
                detail: `${paid.paymentName || 'The payment'} is ${paid.paymentStatus}, and its request is ${
                    paid.requestStatus
                }.`
            };
            this.dispatchEvent(
                new ShowToastEvent({
                    title: 'Cash payment recorded',
                    message: `${this.money(paid.amount, paid.currencyCode)} recorded and added to the transaction list.`,
                    variant: 'success'
                })
            );
            // Must clear busy before closing - handleCloseCashConfirm refuses to close while busy.
            this.busy = false;
            this.handleCloseCashConfirm();
            this.refreshTransactions();
        } catch (e) {
            this.cashConfirmError = this.readError(e);
            this.busy = false;
        }
    }

    handleSelectUrl(event) {
        event.target.select();
    }

    handleCopy() {
        const box = this.template.querySelector('.pf-gl-url input');
        if (!box) {
            return;
        }
        box.select();
        /*
         * The clipboard API needs a secure context and a permission the user may not have granted,
         * and it rejects silently when it fails. execCommand is deprecated but works everywhere
         * Lightning runs, so it is the fallback rather than leaving the button dead.
         */
        const done = () => {
            this.copied = true;
            setTimeout(() => {
                this.copied = false;
            }, 2000);
        };
        if (navigator.clipboard && navigator.clipboard.writeText) {
            navigator.clipboard.writeText(box.value).then(done, () => {
                document.execCommand('copy');
                done();
            });
        } else {
            document.execCommand('copy');
            done();
        }
    }

    handleAnother() {
        this.result = undefined;
        this.cashResult = undefined;
        this.error = undefined;
        this.recipients = [];
        this.recipientDraft = '';
        this.message = '';
        this.copied = false;
        this.sendToType = 'Guest';
        this.selectedCommunityUserIds = [];
        this.communityDropdownOpen = false;
    }

    // ---------------------------------------------------------------- formatting

    money(value, currencyCode) {
        if (value === null || value === undefined || value === '') {
            return '—';
        }
        return new Intl.NumberFormat(undefined, {
            style: 'currency',
            currency: currencyCode || this.currencyCode,
            maximumFractionDigits: 2
        }).format(Number(value));
    }

    shortDate(iso) {
        if (!iso) {
            return 'recently';
        }
        return new Date(iso).toLocaleDateString(undefined, { day: 'numeric', month: 'short' });
    }

    /** Full date and time, for the expanded row detail rather than the one-line summary. */
    fullDate(iso) {
        if (!iso) {
            return '—';
        }
        return new Date(iso).toLocaleString(undefined, {
            day: 'numeric',
            month: 'short',
            year: 'numeric',
            hour: 'numeric',
            minute: '2-digit'
        });
    }

    readError(error, fallback) {
        return (
            error?.body?.message ||
            error?.body?.pageErrors?.[0]?.message ||
            error?.message ||
            fallback ||
            'Something went wrong raising the link.'
        );
    }
}