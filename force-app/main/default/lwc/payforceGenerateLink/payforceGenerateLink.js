import { LightningElement, api, wire } from 'lwc';
import { refreshApex } from '@salesforce/apex';
import getLinkContext from '@salesforce/apex/PayForceLinkService.getLinkContext';
import getRelatedRequests from '@salesforce/apex/PayForceLinkService.getRelatedRequests';
import getCommunityUsers from '@salesforce/apex/PayForceLinkService.getCommunityUsers';
import generateLink from '@salesforce/apex/PayForceLinkService.generateLink';
import generateEmiLink from '@salesforce/apex/PayForceLinkService.generateEmiLink';
import resendLink from '@salesforce/apex/PayForceLinkService.resendLink';
import recordCashPayment from '@salesforce/apex/PayForceCashPaymentService.recordCashPayment';
import getTransactionDetail from '@salesforce/apex/PayForceTransactionController.getTransactionDetail';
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

/*
 * The badge on each row says the state in words, so the row never has to be read from a colour alone.
 * Only the statuses whose own name is not what a person would say are listed.
 */
const STATUS_BADGE_TEXT = {
    Captured: 'Paid',
    'Partially Refunded': 'Part refunded'
};

/** The statuses where money actually moved, and so the only ones the collected total counts. */
const SETTLED_STATUSES = new Set(['Captured', 'Refunded', 'Partially Refunded']);

/** Mirrors PayForceScheduledPaymentService.MIN_LEAD_MINUTES. Used only to word the hint under the picker. */
const SCHEDULE_MIN_LEAD_MINUTES = 5;

/** Mirrors PayForceScheduledPaymentService.MAX_AMOUNT - Payment_Request__c.Amount__c is a 16,2 Currency field. */
const SCHEDULE_MAX_AMOUNT = 99999999999999.99;

/**
 * The digit cap every amount field on this page types under - well past any real invoice, but
 * enough to stop a typo or a pasted string of repeated digits from producing a figure that reads
 * back as billions and overflows the summary labels before the server ever gets a chance to
 * refuse it.
 */
const MAX_AMOUNT_DIGITS = 10;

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
    /** The receipt overlay's own data - see openReceipt, called right after a cash payment records. */
    receiptData;
    receiptLoading = false;
    receiptError;
    copied = false;
    resendBusy = false;
    resendNote;

    amount;
    days = '7';
    // True only once somebody picks a window themselves. Until then the record's mapping decides.
    daysChosen = false;
    recipients = [];
    recipientDraft = '';
    message = '';

    // 'Guest' keeps every existing caller's behaviour unchanged.
    sendToType = 'Guest';
    communityUsers = [];
    communityUsersLoaded = false;
    communityUsersError;
    /* Single-select, like Recurring's picker: one request goes to one payer. */
    selectedCommunityUserId;
    communityDropdownOpen = false;

    requests = [];
    transactionsLoaded = false;
    transactionsError;
    refreshing = false;
    expandedRowId;
    /** The row whose actions menu is open, if any. */
    openMenuId;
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
     * Which Community user the link is raised for - picked, never typed.
     *
     * A Community link is only openable by the Experience Cloud user whose account owns it, and
     * startRecurringPayment finds that account from the address. A typed address is where that goes
     * wrong: an Experience Cloud username reads exactly like an email address and is routinely not
     * one (the user signed in as name.community@example.com may well have name@example.com on their
     * Contact), so a plausible-looking address resolves to nobody and the payer is told the payment
     * is not available to their account. Picking from the same list Generate Link offers removes
     * the guess. Its own field, not Generate Link's: that form still offers both audiences and
     * keeps its own multi-select, so sharing one would mean opening this modal could silently
     * change what Generate Link has selected.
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
     * EMI modal state, in its own block and its own fields, for the same reason the Recurring
     * modal's are: two modals and the Generate Link form each pick a Community user, and one shared
     * field between them would mean opening one could silently change what another has selected.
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
            /* The mapping's window for this record's object - shown, never overriding a real choice. */
            if (!this.daysChosen && data.defaultValidDays) {
                this.days = String(data.defaultValidDays);
            }
            if (this.amount === undefined && data.suggestedAmount) {
                this.amount = Number(data.suggestedAmount).toFixed(2);
            }
            /* Only when nothing has been typed or picked yet, so this never overwrites a real choice. */
            if (!this.recipients.length && !this.recipientDraft && (data.defaultRecipients || []).length) {
                this.recipients = [...data.defaultRecipients];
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

    /** Only the link needs somewhere to open - a paused site has nowhere to send a payer to. */
    get siteReady() {
        return !!(this.context && this.context.siteReady);
    }

    /**
     * False when this record's object has no enabled Payment_Object_Mapping__c. Unlike
     * gatewayReady/siteReady, this blocks every method here, Cash included: without a mapping
     * there is no vetted amount field for this object, so nothing on this card can honestly charge
     * anything against it - disableMapping's own message says exactly that.
     */
    get mappingReady() {
        return !!(this.context && this.context.mappingReady);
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
        return this.recipients.length ? '' : "Enter the recipient's email address";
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
        this.selectedCommunityUserId = undefined;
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
            css: u.id === this.selectedCommunityUserId
                ? 'pf-gl-ms-option pf-is-selected'
                : 'pf-gl-ms-option',
            selected: u.id === this.selectedCommunityUserId
        }));
    }

    /* The trigger button already shows the chosen user, so the open dropdown only offers the rest. */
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
        const chosen = (this.communityUsers || []).find((u) => u.id === this.selectedCommunityUserId);
        if (!chosen) {
            return 'Select a community user';
        }
        return chosen.name ? `${chosen.name} (${chosen.email})` : chosen.email;
    }

    get communityDropdownClass() {
        return this.communityDropdownOpen ? 'pf-gl-ms-panel pf-is-open' : 'pf-gl-ms-panel';
    }

    handleToggleCommunityDropdown() {
        this.communityDropdownOpen = !this.communityDropdownOpen;
    }

    /** One request goes to one payer, so picking a user replaces whoever was picked before. */
    handleSelectCommunityUser(event) {
        const id = event.currentTarget.dataset.id;
        const user = (this.communityUsers || []).find((u) => u.id === id);
        if (!user) {
            return;
        }
        this.selectedCommunityUserId = id;
        this.recipients = [user.email];
        this.communityDropdownOpen = false;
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
    /*
     * Both are hidden for a Guest, not merely disabled.
     *
     * Neither flow can be raised for one: their modals ask for a Community user and send
     * sendToType Community, because a Guest never signs in - nothing on their side carries a
     * subscription from one billing cycle to the next, or an instalment plan from one payment to
     * the next. A disabled button would be a promise the audience cannot keep; an absent one says
     * what is actually on offer.
     *
     * The merchant's own toggle still wins: a type switched off in the Configuration Hub stays off
     * for either audience.
     */
    get showRecurring() {
        return this.paymentTypeFlags['Recurring Payment'] !== false && this.isCommunityType;
    }
    get showEmi() {
        return this.paymentTypeFlags.EMI !== false && this.isCommunityType;
    }

    /**
     * A recipient is required now, for both audiences.
     *
     * Community always needed one - the link is only openable by the account behind the user
     * picked. Guest did not: an empty box raised a link with nothing to send it to, which is a
     * usable thing (copy it, send it yourself) and also the commonest way to raise a link nobody
     * ever receives.
     *
     * A typed-but-uncommitted address counts. Guest recipients become pills on Enter or blur, and
     * gating on the pills alone would leave the button dead under a perfectly good address the
     * payer can see - handleGenerate commits the draft before it sends anyway.
     */
    get cannotGenerate() {
        return this.busy || !this.hasAmount || !this.gatewayReady || !this.siteReady
            || !this.mappingReady || !this.hasRecipient || this.amountExceedsAvailable;
    }

    /**
     * Mirrors the one check raiseLink itself makes server-side (PayForceLinkService.raiseLink,
     * currentMappedAmount): a typed amount above the record's own mapped field is refused there
     * regardless of what the client does. This is the same rule stated early, so a payer never
     * presses Send only to have the round trip tell them what this page could already see.
     * suggestedAmount is read once when the page loads though, so the server re-checks the live
     * figure anyway rather than trusting this.
     */
    get amountExceedsAvailable() {
        const available = Number(this.context && this.context.suggestedAmount);
        return available > 0 && this.hasAmount && Number(this.amount) > available;
    }

    get amountError() {
        if (!this.amountExceedsAvailable) {
            return '';
        }
        const available = this.money(Number(this.context.suggestedAmount));
        return `This asks for more than the ${available} still owed on this record. Lower the amount, or update the record's own amount first.`;
    }

    get hasAmountError() {
        return Boolean(this.amountError);
    }

    get hasRecipient() {
        return this.hasRecipients || this.isValidEmail(this.recipientDraft);
    }

    /*
     * No gateway or site term, on purpose: cash changing hands needs neither a processor nor a
     * checkout page to open. mappingReady is the one thing that still stops it - without an
     * enabled mapping there is no vetted amount field for this object, so recording a cash payment
     * against it would be a number nobody signed off on, the same reason every other method here
     * refuses it too. A recipient is still required - every action here raises a request against
     * somebody, and the modal-based flows below pre-fill their email from this same recipient, so
     * there has to be one to carry over before they can even open.
     */
    get cannotPayCash() {
        return this.busy || !this.hasAmount || !this.hasRecipient || !this.mappingReady;
    }

    /*
     * Opens a modal with its own amount field, so this button asks nothing of the page's own
     * amount. It still needs siteReady and mappingReady though: a scheduled payment is a link
     * raised for later, through the same checkoutUrl and the same vetted amount field a link
     * raised right now would need, and a paused site or a disabled mapping leaves it with nowhere
     * to send the payer or nothing trustworthy to charge them, just as surely as Generate Link's
     * own checks do.
     */
    get cannotSchedule() {
        return this.busy || !this.hasRecipient || !this.siteReady || !this.mappingReady
            || this.amountEnteredButInvalid;
    }

    /**
     * True only when the top amount field has something typed into it and that something is not a
     * usable positive number (e.g. a negative value) - not when the field is simply empty. Schedule
     * opens its own modal with its own amount field, so an empty top field is a legitimate "I'll
     * type the amount in the modal instead" case and must not disable the button; a bad value typed
     * into the top field is the actual reported bug (Schedule staying enabled next to a
     * greyed-out Generate Link/Pay Cash) and should disable it the same way.
     */
    get amountEnteredButInvalid() {
        return this.amount !== '' && this.amount !== null && this.amount !== undefined && !this.hasAmount;
    }

    /*
     * Its own getter rather than reusing cannotSchedule: both gate on the same four conditions,
     * but Schedule and Recurring open two different modals with two different submit conditions,
     * and a name that says "schedule" on the Recurring button read as a copy-paste rather than a
     * choice.
     */
    get cannotEmi() {
        return this.busy || !this.hasRecipient || !this.siteReady || !this.mappingReady
            || this.amountEnteredButInvalid;
    }

    get cannotRecurring() {
        return this.busy || !this.hasRecipient || !this.siteReady || !this.mappingReady
            || this.amountEnteredButInvalid;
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

    /*
     * Said under the buttons rather than over the card: it costs you one method, not the card. Only
     * true when Cash is genuinely still standing - a missing gateway or a paused site costs every
     * method except Cash, but a disabled mapping (cannotPayCash's own mappingReady check) costs
     * Cash too, and reassuring an admin it still works when it does not would be worse than saying
     * nothing.
     */
    get linkBlockedNote() {
        if (!this.context || (this.gatewayReady && this.siteReady) || !this.mappingReady) {
            return undefined;
        }
        return 'Cash still works without a gateway.';
    }

    get copyLabel() {
        return this.copied ? 'Copied' : 'Copy';
    }

    /* Nothing to resend to when the first send never reached anyone - Copy the link is the offer then. */
    get canResend() {
        return !!(this.result && this.result.sentTo && this.result.sentTo.length);
    }

    get resendLabel() {
        return this.resendBusy ? 'Resending…' : 'Resend Email';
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
            // A fully refunded payment keeps showing what it was for; the badge says it has gone back.
            // Only a partial refund shows what is left, since that is what could still be refunded.
            const showRemaining = paid && status !== 'Refunded';
            const menuOpen = this.openMenuId === r.id;
            return {
                id: r.id,
                paymentId: r.paymentId,
                name: r.name || '—',
                status: status || 'Unknown',
                badgeClass: `pf-gl-badge ${dot || 'pf-is-off'}`,
                badgeText: STATUS_BADGE_TEXT[status] || status || 'Unknown',
                note: this.describe(r, paid, status),
                listNote: this.describeForList(r, paid, status),
                menuOpen,
                menuExpanded: menuOpen ? 'true' : 'false',
                amountText: showRemaining
                    ? this.money(remaining, r.currencyCode)
                    : this.money(r.amount, r.currencyCode),
                originalAmount: r.amount,
                // Braintree can return only the whole payment before it settles, so its refund amount is not editable.
                fullRefundOnly: r.gatewayName === 'Braintree',
                currencyCode: r.currencyCode,
                remaining,
                recipientEmail: r.recipientEmail,
                // A Captured or Partially Refunded payment with balance left to return may be refunded.
                canRefund: paid && (status === 'Captured' || status === 'Partially Refunded') && remaining > 0,
                // Show quick Send icon only for eligible Sent requests (never Cash, completed, or failed).
                showResendQuick:
                    !paid &&
                    status === 'Sent' &&
                    status !== 'Paid' &&
                    status !== 'Captured' &&
                    status !== 'Partially Refunded' &&
                    status !== 'Refunded' &&
                    status !== 'Failed' &&
                    status !== 'Expired' &&
                    status !== 'Cancelled' &&
                    r.paymentType !== 'Cash' &&
                    r.methodType !== 'Cash',
                hasMenuActions: paid && (status === 'Captured' || status === 'Partially Refunded') && remaining > 0,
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

    /**
     * "N results found" under the search box. The pager already states a count, but only once
     * results overflow one page - a search narrowed to a handful of rows showed no count at all.
     * Blank outside of an active search: the full unfiltered list does not need to state its own size.
     */
    get searchResultCountText() {
        if (!this.transactionSearch.trim()) {
            return '';
        }
        const count = this.filteredTransactionRows.length;
        return `${count} ${count === 1 ? 'result' : 'results'} found`;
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
     * The line under the request number in the list. For a payment the badge already says what state
     * it is in, so this drops that word and keeps the when and how: "Oct 1, credit card".
     * A request that has not been paid keeps describe()'s wording, which says things the badge does not.
     */
    describeForList(r, paid, status) {
        if (!paid) {
            return this.describe(r, paid, status);
        }
        const when = this.shortDate(r.processedDate || r.sentDate || r.createdDate);
        const method = r.methodType ? `, ${r.methodType.toLowerCase()}` : '';
        if (status === 'Failed') {
            return r.failureReason ? `${when} — ${r.failureReason}` : when;
        }
        if (status === 'Partially Refunded') {
            const refunded = this.money(Number(r.refundedAmount) || 0, r.currencyCode);
            return `${when}${method} · ${refunded} of ${this.money(r.amount, r.currencyCode)} refunded`;
        }
        return `${when}${method}`;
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
                // scheduledDateTime is the real moment the job fires (PayForceLinkService.RelatedRequest);
                // dueDate is date-only and stays the fallback for a row raised before that field existed.
                const scheduledFor = r.scheduledDateTime
                    ? this.shortDateTime(r.scheduledDateTime)
                    : this.shortDate(r.dueDate);
                return `Scheduled for ${scheduledFor}`;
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

    /** True when the refund has to be the whole remaining balance, so the amount is shown but not editable. */
    get refundAmountLocked() {
        return !!(this.refundRow && this.refundRow.fullRefundOnly);
    }

    /** "No reason" first, then the reasons the refund record accepts; the picked one is marked. */
    get refundReasonChips() {
        return [{ value: '', label: 'No reason' }, ...REFUND_REASONS.map((value) => ({ value, label: value }))].map(
            (opt) => {
                const checked = (this.refundReason || '') === opt.value;
                return {
                    ...opt,
                    checked: checked ? 'true' : 'false',
                    css: checked ? 'pf-gl-reason pf-is-on' : 'pf-gl-reason'
                };
            }
        );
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
        return !(Number(this.scheduleAmount) > 0) || !this.scheduleWhen || !this.isValidEmail(this.scheduleEmail)
            || this.scheduleExceedsAvailable;
    }

    /**
     * The Schedule dialog's own amount, held to the same ceiling as the main Amount box
     * (suggestedAmount, the record's mapped amount). PayForceScheduledPaymentService re-checks the
     * live figure server-side, so this only says early what the server would refuse (QA BUG-053).
     */
    get scheduleExceedsAvailable() {
        const available = Number(this.context && this.context.suggestedAmount);
        const amount = Number(this.scheduleAmount);
        return available > 0 && amount > 0 && amount > available;
    }

    get scheduleAmountError() {
        if (!this.scheduleExceedsAvailable) {
            return '';
        }
        const available = this.money(Number(this.context.suggestedAmount));
        return `This asks for more than the ${available} still owed on this record. Lower the amount, or update the record's own amount first.`;
    }

    get hasScheduleAmountError() {
        return Boolean(this.scheduleAmountError);
    }

    /**
     * What the scheduled request carries as its description: the main form's own "What's this
     * payment for?" when someone wrote one, otherwise the real details of this payment. The box
     * used to be empty with a made-up "Invoice 1042" hint that read like a value (QA BUG-056), and
     * an empty description reached the payer as nothing at all. Read live rather than stored, so a
     * change to the dialog's amount is reflected here too.
     */
    get scheduleDescriptionValue() {
        const typed = (this.scheduleDescription || '').trim();
        if (typed) {
            return typed;
        }
        const amount = Number(this.scheduleAmount);
        const name = this.context && this.context.recordName;
        const parts = [amount > 0 ? `Payment of ${this.money(amount)}` : 'Payment'];
        if (name) {
            parts.push(`for ${name}`);
        }
        return parts.join(' ');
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
        // No free-text address to validate: the picker either named a user or it did not.
        if (!this.recurringCommunityUserId) {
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
        // showEmi only renders this button for Community, and cannotEmi requires a recipient, so
        // selectedCommunityUserId is always the one already picked on the page.
        this.commitRecipients();
        this.showEmiModal = true;
        this.emiAmount = this.hasAmount ? Number(this.amount).toFixed(2) : '';
        this.emiRate = '';
        this.emiMode = undefined;
        this.emiMonths = undefined;
        this.emiDescription = this.message || '';
        this.emiEmail = this.recipients[0] || '';
        this.emiCommunityUserId = this.selectedCommunityUserId;
        this.emiDropdownOpen = false;
        this.emiError = undefined;
        this.emiResult = undefined;
        this.emiCopied = false;
        this.lockBodyScroll();

        // Loaded on open rather than on a toggle: there is no longer a choice that would trigger
        // one, and the picker is the only way to name a recipient.
        await this.loadCommunityUsersOnce();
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
        const clamped = this.clampAmountInput(event.target.value);
        this.emiAmount = clamped;
        event.target.value = clamped;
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

        /*
         * Resolved fresh from communityUsers by id - the same lookup emiDropdownLabel uses to draw
         * the field - rather than trusted from emiEmail, which is only ever assigned once, when the
         * modal opens, from whatever this.recipients held at that moment. A value copied once and
         * never revisited could drift from what the field actually shows: the label read correctly
         * from emiCommunityUserId while the address actually submitted came from a stale or empty
         * emiEmail, so the link was raised with no recipient and no error either - "Nothing was
         * sent" only ever reached the toast, never the payer.
         */
        const chosenEmiUser = (this.communityUsers || []).find((u) => u.id === this.emiCommunityUserId);
        const emiRecipientEmail = chosenEmiUser ? chosenEmiUser.email : '';
        if (!this.isValidEmail(emiRecipientEmail)) {
            this.emiError = 'The selected Community user has no valid email address on file.';
            return;
        }
        // The picked user's own address, which is also what resolves the account the link is
        // shared to - see PayForceLinkService.payerAccountFor.
        const recipients = [emiRecipientEmail.trim()];

        this.emiBusy = true;
        this.emiError = undefined;
        try {
            this.emiResult = await generateEmiLink({
                recordId: this.recordId,
                amount: this.emiAmountNumber,
                currencyCode: this.currencyCode,
                // Never 0 by accident and never the mapped window either: an EMI plan is settled
                // instalment by instalment, so the link has to outlive whatever the Config Hub's
                // expiration setting says. PayForceLinkService.raiseLink enforces this regardless
                // of what is sent here - this just keeps the call site honest about it too.
                validDays: 0,
                recipients,
                message: this.emiDescription,
                sendToType: 'Community',
                months: this.emiMonths,
                annualRate: this.emiNoCost ? 0 : this.emiRateNumber,
                noCost: this.emiNoCost
            });
            this.showToast({
                title: 'EMI link raised',
                message: `Raised for ${this.money(this.emiPlan.total)} - ${this.emiMonths} instalments of ${this.money(this.emiPlan.monthly)}.` +
                    (this.emiResult && this.emiResult.deliveryNote ? ` ${this.emiResult.deliveryNote}` : ''),
                variant: 'success'
            });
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
        if (tab === TAB_PAYMENT) {
            // Ensure switching back to the Payment tab always shows the payment form.
            this.result = undefined;
            this.cashResult = undefined;
        } else if (tab === TAB_TRANSACTIONS) {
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

    handleToggleMenu(event) {
        // Inside the clickable row, and the document click that closes an open menu must not see this one.
        event.stopPropagation();
        const id = event.currentTarget.dataset.id;
        this.openMenuId = this.openMenuId === id ? undefined : id;
    }

    connectedCallback() {
        this._closeMenu = () => {
            if (this.openMenuId) {
                this.openMenuId = undefined;
            }
        };
        document.addEventListener('click', this._closeMenu);
    }

    disconnectedCallback() {
        document.removeEventListener('click', this._closeMenu);
    }

    handleOpenRefund(event) {
        // The Refund item sits inside the now-clickable row - stop it from also toggling detail.
        event.stopPropagation();
        this.openMenuId = undefined;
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

    async handleResendFromMenu(event) {
        event.stopPropagation();
        this.openMenuId = undefined;
        const requestId = event.currentTarget.dataset.id;
        const row = this.transactionRows.find((r) => r.id === requestId);
        if (!row || !row.showResendQuick) {
            return;
        }
        const fallbackRecipients =
            this.context && Array.isArray(this.context.defaultRecipients) ? this.context.defaultRecipients : [];
        const recipients = row.recipientEmail ? [row.recipientEmail] : fallbackRecipients;
        try {
            const note = await resendLink({
                paymentRequestId: row.id,
                recipients
            });
            this.showToast({
                title: 'Payment link resent',
                message: note || `Resent ${row.name}.`,
                variant: 'success'
            });
            this.refreshTransactions();
        } catch (e) {
            this.showToast({
                title: 'Could not resend link',
                message: this.readError(e, 'The email could not be resent.'),
                variant: 'error'
            });
        }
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
        const clamped = this.clampAmountInput(event.target.value);
        this.refundAmount = clamped;
        event.target.value = clamped;
    }

    handleRefundReasonPick(event) {
        this.refundReason = event.currentTarget.dataset.value;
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
                this.showToast({
                    title: 'Refund processed',
                    message: `${this.money(Number(this.refundAmount), row.currencyCode)} refunded on ${row.name}.`,
                    variant: 'success'
                });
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
        // showRecurring only renders this button for Community, and cannotRecurring requires a
        // recipient, so selectedCommunityUserId is always the one already picked on the page.
        this.commitRecipients();
        this.showRecurringModal = true;
        // The page's own amount, if there is one, is a reasonable starting point - same convention
        // handleOpenSchedule uses.
        this.recurringAmount = this.hasAmount ? Number(this.amount).toFixed(2) : '';
        this.recurringFrequency = '';
        this.recurringDescription = this.message || '';
        this.recurringEmail = this.recipients[0] || '';
        this.recurringCommunityUserId = this.selectedCommunityUserId;
        this.recurringDropdownOpen = false;
        this.recurringError = undefined;
        this.lockBodyScroll();

        // Loaded on open rather than on the audience toggle that no longer exists: the picker is
        // the only way to name who is being billed.
        this.loadCommunityUsersOnce();
    }

    /** Shared by the modals that need the list the moment they open. */
    async loadCommunityUsersOnce() {
        if (this.communityUsersLoaded) {
            return;
        }
        try {
            this.communityUsers = await getCommunityUsers();
            this.communityUsersError = undefined;
        } catch (e) {
            this.communityUsersError = this.readError(e, 'Community users could not be loaded.');
        } finally {
            this.communityUsersLoaded = true;
        }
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
        this.recurringCommunityUserId = undefined;
        this.recurringDropdownOpen = false;
        this.recurringError = undefined;
        this.unlockBodyScroll();
    }

    handleRecurringAmount(event) {
        const clamped = this.clampAmountInput(event.target.value);
        this.recurringAmount = clamped;
        event.target.value = clamped;
    }

    handleRecurringFrequency(event) {
        this.recurringFrequency = event.currentTarget.dataset.frequency;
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

    async handleSubmitRecurring() {
        if (!this.recurringFrequency) {
            this.recurringError = 'Choose a billing frequency.';
            return;
        }
        if (!this.recurringCommunityUserId) {
            this.recurringError = 'Choose the Community user this payment is for.';
            return;
        }

        /*
         * Resolved fresh from communityUsers by id, for the same reason handleSubmitEmi does this
         * rather than trusting recurringEmail directly - that field is only ever assigned once, when
         * the modal opens, from whatever this.recipients held at that moment, and could drift from
         * what the field actually shows.
         */
        const chosenRecurringUser = (this.communityUsers || []).find((u) => u.id === this.recurringCommunityUserId);
        const recurringRecipientEmail = chosenRecurringUser ? chosenRecurringUser.email : '';
        if (!this.isValidEmail(recurringRecipientEmail)) {
            this.recurringError = 'The selected Community user has no valid email address on file.';
            return;
        }
        this.recurringEmail = recurringRecipientEmail;

        this.recurringBusy = true;
        this.recurringError = undefined;
        try {
            const result = await startRecurringPayment({
                recordId: this.recordId,
                amount: Number(this.recurringAmount),
                currencyCode: this.currencyCode,
                frequency: this.recurringFrequency,
                description: this.recurringDescription,
                email: recurringRecipientEmail,
                sendToType: 'Community'
            });
            const figure = this.money(Number(this.recurringAmount));
            const cadence = this.recurringFrequency.toLowerCase();
            const note = result && result.deliveryNote ? ` ${result.deliveryNote}` : '';
            this.showToast({
                title: 'Recurring payment set up',
                /*
                 * "raised", not "sent to X" - deliveryNote is the only thing that says what
                 * happened to the email, exactly as the EMI toast above already does it.
                 *
                 * Claiming delivery here said it twice on the happy path, because deliveryNote
                 * on success is literally "Sent to <address>.". Worse, it said it wrongly when
                 * the send failed: the sentence asserted the link had been sent and the note
                 * immediately after it explained that it had not.
                 */
                message: `A Stripe checkout link to start ${figure} billed ${cadence} was raised.${note}`,
                variant: 'success'
            });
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
        // Anything still half-typed in the recipient box counts, same as Generate - and reading it
        // fresh here (rather than whatever it was on page load) is what carries a Send To changed
        // a moment ago into the modal instead of an address the admin already moved past.
        this.commitRecipients();
        this.showScheduleModal = true;
        // The page's own amount, if there is one, is a reasonable starting point - still a field in
        // the modal, still editable, just not started blank when a figure is already in view. The
        // recipient works the same way: cannotSchedule already requires one, so there is always a
        // Send To address to carry over.
        this.scheduleAmount = this.hasAmount ? Number(this.amount).toFixed(2) : '';
        this.scheduleWhen = this.defaultScheduleWhen();
        this.scheduleDescription = this.message || '';
        this.scheduleEmail = this.recipients[0] || '';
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
        const clamped = this.clampAmountInput(event.target.value);
        this.scheduleAmount = clamped;
        event.target.value = clamped;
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
        const amount = Number(this.scheduleAmount);
        if (amount > SCHEDULE_MAX_AMOUNT) {
            this.showScheduleError(`Enter an amount up to ${this.money(SCHEDULE_MAX_AMOUNT)}.`);
            return;
        }
        const when = this.parseScheduleWhen(this.scheduleWhen);
        if (!when) {
            this.showScheduleError('Choose a valid date and time.');
            return;
        }
        // Distinguish "already in the past" from "technically future but too soon" - both used to
        // surface Apex's one lead-time message, which reads as nonsense against a date months old.
        if (when.getTime() <= Date.now()) {
            this.showScheduleError('That date and time have already passed. Choose a time in the future.');
            return;
        }
        if (!this.isValidEmail(this.scheduleEmail)) {
            this.showScheduleError('Enter a valid email address.');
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
                description: this.scheduleDescriptionValue,
                email: this.scheduleEmail
            });
            if (result && result.state === 'SUCCESS') {
                this.showToast({
                    title: 'Payment scheduled',
                    message: 'The payment link will be emailed to ' + this.scheduleEmail + ' when it is sent.',
                    variant: 'success'
                });
            }
            // Must clear the busy flag before closing - handleCloseSchedule refuses to close
            // while scheduling is still in flight, and it is still flagged busy at this point.
            this.scheduleBusy = false;
            this.handleCloseSchedule();
            this.refreshTransactions();
        } catch (e) {
            this.showScheduleError(this.readError(e, 'Something went wrong scheduling the payment.'));
        } finally {
            this.scheduleBusy = false;
        }
    }

    /**
     * Shows a Schedule dialog error and brings it into view. The dialog body scrolls on its own and
     * the error is its last child, so on a short window the message landed below the fold and the
     * payer had to scroll to learn why nothing happened (QA BUG-055). Waits a frame so the element
     * exists and the busy state has settled, and runs on every call - a repeat of the same message
     * re-renders nothing, but the payer still needs pointing at it again.
     */
    showScheduleError(message) {
        this.scheduleError = message;
        // eslint-disable-next-line @lwc/lwc/no-async-operation
        requestAnimationFrame(() => {
            const el = this.template.querySelector('[data-schedule-error]');
            if (!el) {
                return;
            }
            el.scrollIntoView({ behavior: 'smooth', block: 'nearest' });
            el.focus({ preventScroll: true });
        });
    }

    isValidEmail(value) {
        return /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(value || '');
    }

    /**
     * Every amount field on this page runs typed input through this before it is stored - digits
     * and at most one decimal point, the whole-number part capped at MAX_AMOUNT_DIGITS. Filtering
     * on input rather than only validating afterward means a pasted string of repeated digits (or
     * one from a scientific-notation paste) is simply cut down to size, the same posture the ACH
     * routing/account fields already take.
     */
    clampAmountInput(rawValue) {
        let value = String(rawValue == null ? '' : rawValue).replace(/[^\d.]/g, '');
        const firstDot = value.indexOf('.');
        if (firstDot !== -1) {
            value = value.slice(0, firstDot + 1) + value.slice(firstDot + 1).replace(/\./g, '');
        }
        const [whole, decimal] = value.split('.');
        const cappedWhole = (whole || '').slice(0, MAX_AMOUNT_DIGITS);
        return decimal === undefined ? cappedWhole : `${cappedWhole}.${decimal.slice(0, 2)}`;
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
        const clamped = this.clampAmountInput(event.target.value);
        this.amount = clamped;
        event.target.value = clamped;
    }

    handleQuickAmount(event) {
        this.amount = event.currentTarget.dataset.amount;
    }

    handleDays(event) {
        this.days = event.currentTarget.dataset.days;
        this.daysChosen = true;
    }

    /*
     * Null unless somebody picked a window, so the server applies the mapping's setting as it stands
     * when the link is raised - not whatever this page happened to read when it loaded.
     */
    get validDaysToSend() {
        return this.daysChosen ? Number(this.days) : null;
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

    /** One request goes to one payer, so a committed address replaces whoever was there before. */
    commitRecipients() {
        const parts = (this.recipientDraft || '')
            .split(/[,;\s]+/)
            .map((r) => r.trim())
            .filter((r) => r.length > 0);
        if (parts.length) {
            this.recipients = [parts[parts.length - 1]];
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
                validDays: this.validDaysToSend,
                recipients: [...this.recipients],
                message: this.message,
                sendToType: this.sendToType
            });
            // Every other action here (Cash, Schedule, Recurring, EMI) already toasts on success -
            // this was the one left silent. The result panel below still carries the actual link,
            // Copy and Resend buttons, so it stays; the toast is immediate confirmation on top of it.
            this.showToast({
                title: this.hasRecipients ? 'Payment request sent' : 'Payment link generated',
                message: `${this.result.currencyCode} ${Number(this.result.amount).toFixed(2)}, ${this.expiryLabel}.`,
                variant: 'success'
            });
            // Reset the Payment tab form state and switch to Transactions.
            this.handleAnother();
            this.activeTab = TAB_TRANSACTIONS;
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
            this.showToast({
                title: 'Cash payment recorded',
                message: `${this.money(paid.amount, paid.currencyCode)} recorded and added to the transaction list.`,
                variant: 'success'
            });
            // Must clear busy before closing - handleCloseCashConfirm refuses to close while busy.
            this.busy = false;
            this.handleCloseCashConfirm();
            this.refreshTransactions();
            this.openReceipt(paid.paymentId);
        } catch (e) {
            this.cashConfirmError = this.readError(e);
            this.busy = false;
        }
    }

    /**
     * Opens the receipt overlay right after a cash payment records - the redirect-to-receipt this
     * console gets, since there is no page to navigate away to. Reuses the same
     * PayForceTransactionController.getTransactionDetail the Transactions list's own View button
     * calls, rather than shaping a receipt out of the narrower CashPayment wrapper recordCashPayment
     * returned - the detail carries the merchant's logo and every field the receipt shows that a cash
     * payment's own result does not (merchant name, transaction token, payer name).
     */
    async openReceipt(paymentId) {
        if (!paymentId) {
            return;
        }
        this.receiptData = null;
        this.receiptError = undefined;
        this.receiptLoading = true;
        const dialog = this.template.querySelector('c-payforce-receipt');
        if (dialog) {
            dialog.openDialog();
        }
        try {
            this.receiptData = await getTransactionDetail({ paymentId });
        } catch (e) {
            this.receiptError = this.readError(e, 'The receipt could not be loaded.');
        } finally {
            this.receiptLoading = false;
        }
    }

    handleReceiptClosed() {
        this.receiptData = null;
        this.receiptError = undefined;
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

    /*
     * Re-sends the exact email the first send did - same link, same amount - to whoever it
     * actually reached (result.sentTo), rather than raising a second Payment_Request__c/
     * Payment_Link__c. Transactions must not gain a row or its count move just because the payer
     * said they never got it.
     */
    async handleResendEmail() {
        if (!this.result || !this.canResend) {
            return;
        }
        this.resendBusy = true;
        this.resendNote = undefined;
        try {
            this.resendNote = await resendLink({
                paymentRequestId: this.result.paymentRequestId,
                recipients: [...this.result.sentTo]
            });
        } catch (e) {
            this.resendNote = this.readError(e, 'The email could not be resent.');
        } finally {
            this.resendBusy = false;
        }
    }

    handleAnother() {
        this.result = undefined;
        this.cashResult = undefined;
        this.error = undefined;
        this.resendBusy = false;
        this.resendNote = undefined;
        this.recipients = [];
        this.recipientDraft = '';
        this.message = '';
        this.copied = false;
        this.sendToType = 'Guest';
        this.selectedCommunityUserId = undefined;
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

    /** Like shortDate, with the time of day too - for the one line that promises a specific
        moment rather than just a day: a Scheduled request without a time reads as less certain
        than it actually is. */
    shortDateTime(iso) {
        if (!iso) {
            return 'recently';
        }
        return new Date(iso).toLocaleString(undefined, {
            day: 'numeric',
            month: 'short',
            hour: 'numeric',
            minute: '2-digit'
        });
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

    showToast({ title, message, variant = 'info' }) {
        const toast = this.template.querySelector('c-payforce-toast');
        if (toast) {
            toast.show({ title, message, variant });
        }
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