/**
 * payforceGuestCheckout
 * =====================
 * The GUEST checkout page, and the only component in the guest flow that talks to Apex.
 *
 * It draws nothing itself. Everything a payer sees is c/payforceCheckoutSurface - the same
 * component the Community checkout renders and the same one the Config Hub's Live Portal preview
 * renders - handed a PayForceCheckoutDesign.Surface resolved from the merchant's own
 * Site_Configuration__c. That is what keeps the preview and the checkout identical: there is one
 * template and one Apex resolver, not a pair on each side that somebody has to keep in step.
 *
 * WHAT THIS PAGE OWNS
 *   The link token, the wire, the Stripe round trip and the money. The surface reports what the
 *   payer did (pfcommit, pfinstalments) and this component decides what happens, because a
 *   presentation component must never be the thing that can authorise a charge.
 *
 * HOW IT DIFFERS FROM THE COMMUNITY PAGE
 *   Only in ways that follow from nobody being signed in:
 *     1. It calls PayForceCheckoutControllerGuest, which refuses any link raised for a Community
 *        payer. That refusal is the whole security boundary between the two flows.
 *     2. There is no login redirect. The visitor is always unauthenticated and there is no account
 *        to send them to.
 *     3. A paid guest stays on the confirmation rather than being forwarded to the site home, which
 *        requires a login they do not have.
 *   The page itself - layout, colours, typography, row order - is identical.
 *
 * SECURITY
 *   No card number is collected, held, formatted, logged or transmitted here. The fields the payer
 *   types into are Stripe's own iframes, mounted inside our layout; the PAN is entered on Stripe's
 *   origin and what returns is an opaque PaymentIntent id. There is no <input> of ours for card
 *   data anywhere in this bundle and there must never be one.
 *
 *   ACH is the one exception, and a deliberate one - see prepareBankInstrument's own header. Stripe's
 *   hosted bank-account UI needs a browser API Lightning Web Security refuses to grant, so a
 *   routing and account number are read from two plain inputs of ours and handed straight to
 *   stripe.confirmUsBankAccountPayment. They are never sent to Apex or logged, and they are not
 *   PCI DSS-regulated the way a card PAN is - but they do pass through this component's own code,
 *   unlike everything else on this page.
 *
 *   Every string that originates outside this component - a gateway message, an Apex exception -
 *   passes payerSafeMessage before it is rendered, because this page is served to anonymous payers
 *   and a raw gateway body can echo back the request it was sent.
 */
import { LightningElement, api, wire } from 'lwc';
import getCheckoutContext from '@salesforce/apex/PayForceCheckoutControllerGuest.getCheckoutContext';
import preparePayment from '@salesforce/apex/PayForceCheckoutControllerGuest.preparePayment';
import prepareBankPayment from '@salesforce/apex/PayForceCheckoutControllerGuest.prepareBankPayment';
import prepareUpiPayment from '@salesforce/apex/PayForceCheckoutControllerGuest.prepareUpiPayment';
import confirmPayment from '@salesforce/apex/PayForceCheckoutControllerGuest.confirmPayment';
import authorizePayment from '@salesforce/apex/PayForceCheckoutControllerGuest.authorizePayment';
import authorizeBankPayment from '@salesforce/apex/PayForceCheckoutControllerGuest.authorizeBankPayment';
import prepareBraintreeCheckout from '@salesforce/apex/PayForceCheckoutControllerGuest.prepareBraintreeCheckout';
import prepareRazorpayCheckout from '@salesforce/apex/PayForceCheckoutControllerGuest.prepareRazorpayCheckout';
import confirmRazorpayPayment from '@salesforce/apex/PayForceCheckoutControllerGuest.confirmRazorpayPayment';
import createPayPalOrder from '@salesforce/apex/PayForceCheckoutControllerGuest.createPayPalOrder';
import capturePayPalOrder from '@salesforce/apex/PayForceCheckoutControllerGuest.capturePayPalOrder';
import getReceipt from '@salesforce/apex/PayForceCheckoutControllerGuest.getReceipt';
import { take as takeStashedLink } from 'c/payforceLinkStash';
import {
    loadStripeJs, appearanceFromTheme, createBodyPortal,
    loadBraintreeJs, braintreeStyleFromTheme
} from 'c/payforceGatewayLoader';

/**
 * The one link kind this page cannot serve.
 *
 * A subscription is the case where being signed in is not merely how the payer sees the page: it
 * is what ties the person authorising the first billing cycle to the account billed on every one
 * after it. PayForceRecurringPaymentService is `with sharing` and unreachable by a Guest User, so a
 * recurring link is refused here rather than quietly charged once.
 */
const KIND_RECURRING = 'recurring';

/* -------------------------------------------------------------------------------------------
 * Copy
 * ----------------------------------------------------------------------------------------- */

/** Matches PayForceCheckoutControllerGuest's own wording, used when the wire itself fails. */
const GENERIC_INVALID_MESSAGE = 'This payment link is not valid.';

/** Shown when Apex reported a failure but gave no message worth repeating to a payer. */
const GENERIC_FAILURE_MESSAGE = 'This payment could not be authorised. Please try again.';

/** Shown in the card block when Elements cannot be brought up at all. Never blames the payer. */
const CARD_UNAVAILABLE_MESSAGE =
    'The payment fields could not be loaded. Please refresh the page, or try again shortly.';

/** Shown when the browser itself (not the gateway) has nothing usable for Apple Pay to offer. */
const APPLE_PAY_UNAVAILABLE_MESSAGE = 'Apple Pay is not available on this device or browser.';

/**
 * Mirrors PayForceStripeAdapter.ZERO_DECIMAL - currencies Stripe bills in whole units. Needed here
 * because Stripe's PaymentRequest total.amount, like every other Stripe minor-unit amount, wants
 * cents for most currencies but whole units for these - see minorUnitsForStripe.
 */
const ZERO_DECIMAL_CURRENCIES = new Set([
    'BIF', 'CLP', 'DJF', 'GNF', 'JPY', 'KMF', 'KRW', 'MGA',
    'PYG', 'RWF', 'UGX', 'VND', 'VUV', 'XAF', 'XOF', 'XPF'
]);

/**
 * A best-effort currency-to-country map for Stripe's PaymentRequest `country` option - see
 * payforceCheckout.js's own copy of this comment for the full reasoning.
 */
const COUNTRY_BY_CURRENCY = { USD: 'US', INR: 'IN', GBP: 'GB', EUR: 'IE', AUD: 'AU', CAD: 'CA' };

/*
 * Matches PayForcePayPalAdapter.CHANNEL_CARD / CHANNEL_REDIRECT. Apex constants cannot be imported
 * into an LWC, so the two string literals are declared here once and used everywhere this page
 * names a channel, rather than typed inline at each call site.
 */
const PAYPAL_CHANNEL_CARD = 'card';
const PAYPAL_CHANNEL_REDIRECT = 'redirect';

/** A recurring link reached the guest page. See KIND_RECURRING. */
const RECURRING_NOT_GUEST_MESSAGE =
    'This is a recurring payment. Please sign in with the account it was sent to in order to set it up.';

/** Orbit captions. */
const LOADING_CAPTION = 'Loading checkout';
const IN_FLIGHT_CAPTION = 'Awaiting gateway';

/* -------------------------------------------------------------------------------------------
 * The gate on text that came from outside this component
 *
 * A gateway puts its RAW HTTP RESPONSE BODY into an error message on a non-2xx. Storing it is
 * right; printing it verbatim to an anonymous payer is not - it is vendor-controlled, unbounded,
 * and on a badly behaved gateway can echo back the request it was sent.
 * ----------------------------------------------------------------------------------------- */

/** Longer than this is a payload, not a sentence a payer can use. */
const MAX_DISPLAYED_MESSAGE_LENGTH = 200;

/** Markup and JSON punctuation: the signature of a raw body rather than a message. */
const UNSAFE_MESSAGE_CHARACTERS = /[<>{}[\]\\]/;

/**
 * Twelve or more consecutive digits is PAN-shaped. A card number can only ever reach this page
 * through an echoing gateway body, and the platform's hard rule is that one is never displayed,
 * logged or transmitted - so the run is refused whatever it turns out to be.
 */
const DIGIT_RUN = /\d{12,}/;

/** Without a letter it is a code, not a message. */
const HAS_LETTER = /[a-z]/i;

export default class PayforceGuestCheckout extends LightningElement {
    /**
     * The opaque link token. Normally arrives in the URL, put there by payforceLinkLanding; the
     * design attribute is kept so the component can also be pinned to a fixed token for previewing.
     * It is the only credential this page has.
     */
    @api linkToken;

    /**
     * Supplied automatically on a lightning__RecordPage placement. Accepted so the component can be
     * placed there, but deliberately NOT used to resolve the checkout: the controller takes no
     * record Id from the client.
     */
    @api recordId;

    /** The GuestCheckoutContext from Apex, or null while the wire is outstanding. */
    context = null;

    /** True once the wire has answered, either way. Distinguishes "loading" from "invalid". */
    contextResolved = false;

    /** True from the moment the commit is accepted until the payment settles. */
    busy = false;

    /** True once Apex has confirmed the hold. */
    authorized = false;

    /** True while Razorpay auto-opens on initial page load so the first page stays hidden. */
    razorpayAutoOpening = false;
    _razorpayAutoOpened = false;

    /** Inline failure text shown beneath the button. */
    errorMessage = '';

    /** The receipt overlay's own data - see openReceipt, called right after a payment confirms. */
    receiptData;
    receiptLoading = false;
    receiptError;

    /** Which instalments the payer has ticked. Owned here; the surface only reports changes. */
    selectedInstalments = [];

    /* ---------------------------------------------------------------------------------------
     * Stripe Elements
     *
     * Plain properties, not tracked state: none is rendered, and making the Stripe instance
     * reactive would re-run the mount on every unrelated re-render.
     * ------------------------------------------------------------------------------------- */

    _stripe = null;
    _elements = null;
    /** The three split card elements. Only the number is passed to Stripe; it finds the others. */
    _cardNumber = null;
    _cardExpiry = null;
    _cardCvc = null;
    _intentId = null;
    /** Authorises confirming this one payment. Minted per page load, never stored on a record. */
    _clientSecret = null;

    /*
     * The bank-account (ACH) instrument, held entirely separately from the card properties above -
     * see payforceCheckout.js's own copy of this comment for why. No Element and no elements()
     * group, unlike the card properties - see prepareBankInstrument's header on why.
     */
    _bankStripe = null;
    _bankIntentId = null;
    _bankClientSecret = null;

    /*
     * The UPI instrument, held entirely separately from the card and bank properties above - same
     * posture as _bankStripe, for the same reason: no Element and no elements() group, since the VPA
     * is a plain input of ours, not a gateway iframe.
     */
    _upiStripe = null;
    _upiIntentId = null;
    _upiClientSecret = null;
    /** The QR code and pay link of a UPI payment awaiting approval - drawn by the surface. */
    upiQr;

    /*
     * The Apple Pay instrument - a Stripe Payment Request Button, not a split Element. See
     * payforceCheckout.js's own copy of this comment for the full reasoning.
     */
    _applePayStripe = null;
    _applePayIntentId = null;
    _applePayClientSecret = null;
    _applePayButton = null;

    /*
     * ACH microdeposit verification - the in-page step submitVerificationCode drives. See
     * payforceCheckout.js's own copy of this comment for why this exists instead of a redirect to
     * Stripe's hosted page.
     */
    verificationPending = false;
    verificationCode = '';
    verificationError = '';
    verificationHostedUrl = '';
    _pendingPaymentId = null;

    /** Which instrument is currently ready to pay with - 'card', 'bank', or null before either is. */
    _mountedKind = null;

    /**
     * Which instrument kinds have already had ONE mount attempt, successful or not. Never retried -
     * see payforceCheckout.js's own copy of this comment for why.
     */
    _attemptedKinds = new Set();

    /** True while a mount is in flight, so a re-render mid-await cannot start a second one. */
    _mountInFlight = false;

    /** True while Elements is being brought up, so the mask covers the mount rather than a gap. */
    instrumentPending = true;

    /** Why the card fields could not be shown. Rendered in the card block, not under the button. */
    instrumentError = '';

    /**
     * True once all three Stripe fields are mounted and a card can actually be typed.
     *
     * The pay button is disabled until then. Without this a payer on a checkout whose publishable
     * key is missing sees empty boxes, presses a perfectly live-looking button and gets an error -
     * when the page already knew there was nothing to pay with.
     */
    cardReady = false;

    /** The mounted PayPal Card Fields instance, once eligible and rendered. Null on every other gateway. */
    _payPalCardField = null;

    /**
     * The three createBodyPortal() handles Card Fields mounted into - see payforceCheckout.js's
     * own copy of this comment for why they exist at all.
     */
    _payPalPortals = [];

    /**
     * True once this page has already fallen back to PayPal's redirect page for a field that never
     * finished initializing - see payforceCheckout.js's own copy of this comment for why.
     */
    _payPalFallbackAttempted = false;

    /**
     * The "payer-action" link from the most recent PayPal card order, when 3-D Secure was required -
     * see PayForcePayPalAdapter.OrderResult.payerActionUrl's own header. UNVERIFIED whether Card
     * Fields' own submit() always resolves that challenge itself; this is the safety net offered to
     * the payer if it does not - see handlePayPalCommit's catch block.
     */
    _payPalPayerActionUrl = null;

    /* ---------------------------------------------------------------------------------------
     * Finding the token
     * ------------------------------------------------------------------------------------- */

    /**
     * The wire is the only thing that can resolve this page, and only if it actually runs. A
     * placement whose linkToken was never bound hands over undefined, and an Apex wire adapter given
     * an undefined reactive parameter is not guaranteed to call the server at all - which would
     * leave a payer watching the Orbit spin instead of being told what is wrong.
     *
     * So the tokenless case is resolved locally, to exactly what the controller returns for a blank
     * token. The two paths cannot disagree.
     */
    connectedCallback() {
        this.urlRecordId = this.recordIdFromUrl();
        this.linkKind = this.kindFromUrl();

        /*
         * PayPal appends its own token=<orderId>&PayerID=<id> onto whatever query string this page's
         * URL already carried, on the way back from approval. c__paypal / c__paypalcancelled are this
         * page's own markers (added in payPalReturnUrl), present only on a genuine PayPal round trip -
         * never on first load. They matter here because 'token' is ALSO one of this page's own
         * accepted names for the link token itself (see URL_TOKEN_KEYS): on an ordinary load that
         * alias is exactly what a payer's own link looks like, but on a PayPal return it would collide
         * with PayPal's order id and read the wrong value as the link token entirely. Detected first,
         * so the fallback below can route around tokenFromUrl()'s normal priority just this once.
         */
        const params = new URLSearchParams(window.location.search);
        const isPayPalRoundTrip = params.has('c__paypal') || params.has('c__paypalcancelled');

        if (!this.hasLinkToken) {
            /*
             * The URL first, then whatever payforceLinkLanding set aside. This page is public, so
             * unlike the Community checkout there is no login round trip to lose the query string
             * across. The stash is still read as a fallback, because the landing page writes both.
             */
            const fromUrl = isPayPalRoundTrip
                ? (params.get('c__linkToken') || params.get('linkToken') || params.get('t'))
                : this.tokenFromUrl();
            const carried = fromUrl ? { token: fromUrl, recordId: null, kind: null } : takeStashedLink();
            if (carried) {
                this.linkToken = carried.token;
                if (!fromUrl && !this.urlRecordId) {
                    this.urlRecordId = carried.recordId;
                }
                if (!fromUrl && carried.kind) {
                    this.linkKind = carried.kind;
                }
            } else {
                this.context = null;
                this.contextResolved = true;
                return;
            }
        }

        /*
         * Coming back from a method that had to leave the page. Most cards confirm in place - see
         * handleCommit's redirect: 'if_required'. A method needing a bank page (3DS, UPI) returns
         * here with the intent named in the query. The redirect is not evidence: the id goes to
         * Apex, which asks Stripe what actually happened.
         */
        const returnedIntent = params.get('payment_intent');
        if (returnedIntent && returnedIntent.startsWith('pi_')) {
            this.confirmReturn(returnedIntent);
            return;
        }

        /*
         * Coming back from PayPal approval. PayerID is present only once the payer actually
         * approved; token alone (PayPal still sends it back on a cancel) is not evidence of
         * anything, so nothing is captured without both.
         */
        if (isPayPalRoundTrip) {
            const payPalOrderId = params.get('token');
            const payerId = params.get('PayerID');
            if (payPalOrderId && payerId) {
                this.handlePayPalReturn(payPalOrderId);
            } else if (params.has('c__paypalcancelled')) {
                this.errorMessage = 'The PayPal payment was not completed.';
            }
        }
    }

    /*
     * The token can arrive under more than one name, and all of them are real. Lightning only keeps
     * custom URL parameters carrying the c__ prefix, so the internal placement reads c__linkToken
     * where an Experience Cloud page reads a plain token. `t` is what payforceLinkLanding forwards.
     */
    static URL_TOKEN_KEYS = ['c__linkToken', 'linkToken', 'token', 't'];
    static URL_RECORD_KEYS = ['id', 'c__id', 'recordId'];
    static URL_KIND_KEYS = ['c__kind', 'kind'];

    linkKind = null;
    urlRecordId;

    /** Reads the first non-blank value among the accepted names for one thing. */
    fromUrl(keys) {
        try {
            const params = new URLSearchParams(window.location.search);
            for (const key of keys) {
                const value = params.get(key);
                if (value && value.trim().length > 0) {
                    return value.trim();
                }
            }
            return null;
        } catch (e) {
            return null;
        }
    }

    tokenFromUrl() {
        return this.fromUrl(PayforceGuestCheckout.URL_TOKEN_KEYS);
    }
    recordIdFromUrl() {
        return this.fromUrl(PayforceGuestCheckout.URL_RECORD_KEYS);
    }
    kindFromUrl() {
        return this.fromUrl(PayforceGuestCheckout.URL_KIND_KEYS);
    }

    get hasLinkToken() {
        return typeof this.linkToken === 'string' && this.linkToken.trim().length > 0;
    }

    get isRecurringLink() {
        return String(this.linkKind || '').toLowerCase() === KIND_RECURRING;
    }

    /* ---------------------------------------------------------------------------------------
     * The wire
     * ------------------------------------------------------------------------------------- */

    /**
     * The controller never throws for a rejected link - a rejection arrives as data with valid
     * false - so the error branch here means the call itself failed: the Guest profile without
     * PayForceCheckoutControllerGuest enabled, or a network failure. Reported with the same generic
     * wording a bad token gets, because a payer cannot act on the difference.
     */
    @wire(getCheckoutContext, { linkToken: '$linkToken' })
    wiredCheckoutContext({ data, error }) {
        this.contextResolved = true;
        if (data) {
            this.context = data;
            this.seedSelection();
            if (this.isValid && this.isRazorpay && !this._razorpayAutoOpened) {
                this._razorpayAutoOpened = true;
                this.razorpayAutoOpening = true;
                Promise.resolve().then(() => this.commitRazorpayPayment());
            }
            return;
        }
        if (error) {
            this.context = null;
        }
    }

    /**
     * True when the URL names one record and the link was raised from another.
     *
     * Both have to be present to disagree. When they differ the address has been edited, and
     * rendering somebody else's amount under an id the payer chose is worse than refusing.
     */
    get recordIdMismatch() {
        const claimed = this.urlRecordId;
        const actual = this.context && this.context.relatedRecordId;
        if (!claimed || !actual) {
            return false;
        }
        /* Ids are case sensitive, but the 15 and 18 character forms are the same record. */
        return claimed.substring(0, 15) !== actual.substring(0, 15);
    }

    /* ---------------------------------------------------------------------------------------
     * Render state
     * ------------------------------------------------------------------------------------- */

    get isLoading() {
        return !this.contextResolved || (this.isValid && this.isRazorpay && this.razorpayAutoOpening);
    }

    get showCheckoutSurface() {
        return this.isValid && !(this.isRazorpay && this.authorized);
    }

    get isRazorpayCompleted() {
        return this.isValid && this.isRazorpay && this.authorized;
    }

    get orbitLabel() {
        return this.busy ? IN_FLIGHT_CAPTION : LOADING_CAPTION;
    }

    /**
     * A mismatched id fails here rather than being ignored. Ignoring it would render the right
     * payment under an id the payer supplied, which reads as confirmation that the id was accepted.
     */
    get isValid() {
        return (
            Boolean(this.context && this.context.valid === true) &&
            !this.recordIdMismatch &&
            !this.isRecurringLink
        );
    }

    get invalidReason() {
        /*
         * The recurring message is the one rejection that names its own cause, and it can: the link
         * is good, and saying so tells the payer the one thing that gets them paid. It is only ever
         * reached for a link the controller already resolved as valid.
         */
        if (this.isRecurringLink && this.context && this.context.valid === true) {
            return RECURRING_NOT_GUEST_MESSAGE;
        }
        /* Deliberately the same sentence a bad token gets: the difference is not the payer's to know. */
        if (this.recordIdMismatch) {
            return GENERIC_INVALID_MESSAGE;
        }
        if (this.context && this.context.invalidReason) {
            return this.context.invalidReason;
        }
        return GENERIC_INVALID_MESSAGE;
    }

    get isBusy() {
        return this.busy;
    }
    get isAuthorized() {
        return this.authorized;
    }

    /* ---------------------------------------------------------------------------------------
     * What the surface renders
     *
     * Getters rather than reaching into context in the template: the loading and invalid branches
     * render with context null, and a template that dereferences null throws where a getter simply
     * returns undefined.
     * ------------------------------------------------------------------------------------- */

    get design() {
        return this.context ? this.context.design : undefined;
    }
    get merchantName() {
        return this.context ? this.context.merchantName : undefined;
    }
    get amount() {
        /*
         * For a plan the headline is what the ticked instalments come to - the figure the button is
         * about to charge. Anything without a plan reports the link's own amount, untouched.
         */
        if (!this.context) {
            return undefined;
        }
        return this.hasEmiPlan ? this.selectedInstalmentTotal : this.context.amount;
    }
    get currencyCode() {
        return this.context ? this.context.currencyCode : undefined;
    }
    get invoiceReference() {
        return this.context ? this.context.invoiceReference : undefined;
    }
    get dueDate() {
        return this.context ? this.context.dueDate : undefined;
    }

    /** The moment the link stops working - the pay-by time the surface shows with its time zone. */
    get expiresOn() {
        return this.context ? this.context.expiresOn : undefined;
    }
    get paymentMethods() {
        return this.context ? this.context.paymentMethods : undefined;
    }
    get gatewayName() {
        return this.context ? this.context.gatewayName : undefined;
    }
    get gatewayPublicKey() {
        return this.context ? this.context.gatewayPublicKey : undefined;
    }
    get gatewayEnvironment() {
        return this.context ? this.context.gatewayEnvironment : undefined;
    }
    get authorizeNetApiLoginId() {
        return this.context ? this.context.authorizeNetApiLoginId : undefined;
    }
    get isAuthorizeNet() {
        return this.gatewayName === 'Authorize.Net';
    }
    get isRazorpay() {
        return this.gatewayName === 'Razorpay';
    }
    get isPayPal() {
        return this.gatewayName === 'PayPal';
    }
    get emiMonths() {
        return this.context ? this.context.emiMonths : undefined;
    }
    get emiPrincipal() {
        return this.context ? this.context.emiPrincipal : undefined;
    }
    get emiMonthlyAmount() {
        return this.context ? this.context.emiMonthlyAmount : undefined;
    }
    get emiFinalAmount() {
        return this.context ? this.context.emiFinalAmount : undefined;
    }
    get emiTotalPayable() {
        return this.context ? this.context.emiTotalPayable : undefined;
    }
    get emiTotalInterest() {
        return this.context ? this.context.emiTotalInterest : undefined;
    }
    get emiInterestRate() {
        return this.context ? this.context.emiInterestRate : undefined;
    }
    get emiNoCost() {
        return Boolean(this.context && this.context.emiNoCost);
    }
    get emiInstalments() {
        return this.context ? this.context.emiInstalments : undefined;
    }

    /* ---------------------------------------------------------------------------------------
     * The instalment plan
     * ------------------------------------------------------------------------------------- */

    get hasEmiPlan() {
        return Boolean(this.context && this.context.emiMonths > 0);
    }

    get unpaidInstalments() {
        if (!this.context || !this.context.emiInstalments) {
            return [];
        }
        return this.context.emiInstalments.filter((i) => i.paid !== true);
    }

    get selectedInstalmentTotal() {
        return this.unpaidInstalments
            .filter((i) => this.selectedInstalments.includes(i.instalmentNumber))
            .reduce((sum, i) => sum + Number(i.amount), 0);
    }

    /** The instalment numbers as Apex reads them back: "1,3". */
    get selectionParameter() {
        return [...this.selectedInstalments].sort((a, b) => a - b).join(',');
    }

    _selectionSeeded = false;

    /**
     * Seeded to the earliest unpaid instalment and nothing else: paying the next one due is what a
     * payer on a plan came here to do, and it is the smaller commitment - ticking more is one click,
     * noticing that everything was ticked and clearing it is a mistake waiting to happen.
     *
     * Seeded once. A re-render must never silently re-tick something the payer has just cleared.
     */
    seedSelection() {
        if (this._selectionSeeded || !this.hasEmiPlan) {
            return;
        }
        /*
         * An instalment named in the address wins, because something named it on purpose - the Pay
         * button on My Payments sends a payer here for one particular instalment. Filtered against
         * what is actually unpaid, so a stale address cannot tick a settled one. Nothing here is
         * trusted: the amount is decided server-side from the same list.
         */
        const asked = this.instalmentNumbersFromUrl().filter((n) =>
            this.unpaidInstalments.some((i) => i.instalmentNumber === n)
        );
        if (asked.length > 0) {
            this.selectedInstalments = asked;
            this._selectionSeeded = true;
            return;
        }
        const next = this.unpaidInstalments[0];
        this.selectedInstalments = next ? [next.instalmentNumber] : [];
        this._selectionSeeded = true;
    }

    instalmentNumbersFromUrl() {
        return String(this.instalmentsFromUrl() || '')
            .split(',')
            .map((part) => Number(part.trim()))
            .filter((n) => Number.isInteger(n) && n > 0);
    }

    /** The instalments this payer ticked before a redirect took them away - see returnUrl. */
    instalmentsFromUrl() {
        try {
            return new URL(window.location.href).searchParams.get('c__emi');
        } catch (e) {
            return null;
        }
    }

    /** The name the payer typed before a redirect-based method took them away - see returnUrl. */
    payerNameFromUrl() {
        try {
            return new URL(window.location.href).searchParams.get('c__payer');
        } catch (e) {
            return null;
        }
    }

    /** The chip the payer had selected before a redirect-based method took them away - see returnUrl. */
    methodTypeFromUrl() {
        try {
            return new URL(window.location.href).searchParams.get('c__method');
        } catch (e) {
            return null;
        }
    }

    handleInstalmentsChanged(event) {
        this.selectedInstalments = event.detail.selected;
    }

    /**
     * Which chip - Credit Card, Debit Card, ACH, Apple Pay - the payer has picked. The surface only
     * reports the change; this page is what carries it through to confirmPayment, the same division
     * of labour as handleInstalmentsChanged above. handleMethodChanged itself lives further down,
     * next to renderedCallback and ensureInstrumentFor, which it shares its logic with.
     */
    selectedMethod;

    /* ---------------------------------------------------------------------------------------
     * Bringing up the card fields
     * ------------------------------------------------------------------------------------- */

    /**
     * Mounts the right instrument once the valid branch has actually rendered its container.
     *
     * Only ever handles the FIRST mount - the merchant's un-clicked default method, whichever it is.
     * A later switch between chips is handled directly by handleMethodChanged below, not by waiting
     * for this to run again: this.selectedMethod is never read by this component's own template, so
     * LWC's reactivity has nothing to notice when it changes and does not schedule a re-render on its
     * own - renderedCallback would otherwise only fire again by coincidence, whenever some unrelated
     * template-bound property happened to change first. ensureInstrumentFor is what both paths share.
     */
    renderedCallback() {
        if (!this.isValid || this.authorized) {
            return;
        }
        if (this.isBraintree) {
            // Re-checked on every render, unlike the gateways below - see ensureBraintreeInstrumentFor.
            const braintreeSurface = this.template.querySelector('c-payforce-checkout-surface');
            if (braintreeSurface) {
                this.ensureBraintreeInstrumentFor(braintreeSurface.currentMethod);
            }
            return;
        }
        if (this._mountedKind) {
            return;
        }
        const surface = this.template.querySelector('c-payforce-checkout-surface');
        if (!surface) {
            return;
        }
        this.ensureInstrumentFor(surface.currentMethod);
    }

    /**
     * The payer picked a method chip. Unlike handleInstalmentsChanged/handleAutoPayChanged, this
     * cannot simply record the value and wait for something else to act on it - see renderedCallback
     * above on why nothing else will.
     */
    handleMethodChanged(event) {
        const method = event && event.detail && event.detail.method;
        this.selectedMethod = method;
        this.ensureInstrumentFor(method);
    }

    /**
     * Gets the instrument for the given method ready to pay with, unless it already is one or an
     * attempt already failed once - see _attemptedKinds' own comment on why a failure is never
     * retried automatically.
     */
    ensureInstrumentFor(currentMethod) {
        if (this.isBraintree) {
            this.ensureBraintreeInstrumentFor(currentMethod);
            return;
        }
        /*
         * Authorize.Net has nothing to pre-mount - see payforceCheckout.js's own copy of this guard
         * for the full reasoning. AcceptUI's card form only exists once the payer opens its
         * lightbox, from handleCommit.
         */
        if (this.isRazorpay) {
            // Razorpay takes the payment in its own window, opened from handleCommit - nothing to mount.
            this.cardReady = true;
            return;
        }
        if (this.isAuthorizeNet) {
            /*
             * Nothing to mount, but the surface's "Pay securely" button is disabled on !cardReady -
             * a Stripe-only signal that never fires here otherwise, leaving an Authorize.Net payer
             * looking at a button that never becomes pressable.
             */
            this.cardReady = true;
            return;
        }
        /*
         * PayPal mounts Card Fields - see payforceCheckout.js's mountPayPalCardFields, whose
         * reasoning and _attemptedKinds posture this copy shares exactly.
         */
        if (this.isPayPal) {
            if (this._mountInFlight || this._attemptedKinds.has('paypal-card')) {
                return;
            }
            const surface = this.template.querySelector('c-payforce-checkout-surface');
            if (!surface) {
                return;
            }
            const frame = surface.payPalFrame();
            if (!frame) {
                return;
            }
            this._attemptedKinds.add('paypal-card');
            this._mountInFlight = true;
            this.mountPayPalCardFields(frame);
            return;
        }
        const surface = this.template.querySelector('c-payforce-checkout-surface');
        if (!surface) {
            return;
        }
        const desiredKind = currentMethod === 'ACH' ? 'bank'
            : currentMethod === 'UPI' ? 'upi'
            : currentMethod === 'Apple Pay' ? 'applepay'
            : 'card';
        if (this._mountInFlight || this._mountedKind === desiredKind || this._attemptedKinds.has(desiredKind)) {
            return;
        }
        if (desiredKind === 'bank') {
            // No container to wait for - see prepareBankInstrument's header on why ACH needs no
            // Element mount at all, unlike the card fields below.
            this._attemptedKinds.add('bank');
            this._mountInFlight = true;
            this.unmountCardFields();
            this.resetUpiInstrument();
            this.resetApplePayInstrument();
            this.prepareBankInstrument();
            return;
        }
        if (desiredKind === 'upi') {
            // Same posture as 'bank' above - no Element and no mount, the VPA is a plain input of
            // ours (see upiDetails()), not a gateway iframe.
            this._attemptedKinds.add('upi');
            this._mountInFlight = true;
            this.unmountCardFields();
            this.resetBankInstrument();
            this.resetApplePayInstrument();
            this.prepareUpiInstrument();
            return;
        }
        if (desiredKind === 'applepay') {
            // Unlike bank/upi, this DOES have a container to wait for - see payforceCheckout.js's
            // own copy of this comment for why.
            const applePayMounts = surface.stripeMountPoints();
            if (!applePayMounts || !applePayMounts.applePayButton) {
                return;
            }
            this._attemptedKinds.add('applepay');
            this._mountInFlight = true;
            this.unmountCardFields();
            this.resetBankInstrument();
            this.resetUpiInstrument();
            this.prepareApplePayInstrument(applePayMounts.applePayButton);
            return;
        }
        // All three, or none: a card cannot be taken with two of them on screen.
        const mounts = surface.stripeMountPoints();
        if (!mounts || !mounts.cardNumber || !mounts.cardExpiry || !mounts.cardCvc) {
            return;
        }
        this._attemptedKinds.add('card');
        this._mountInFlight = true;
        this.resetBankInstrument();
        this.resetUpiInstrument();
        this.resetApplePayInstrument();
        this.mountCardFields(mounts);
    }

    /** Tears down the card Elements before the bank or UPI instrument takes over the row they shared. */
    unmountCardFields() {
        [this._cardNumber, this._cardExpiry, this._cardCvc].forEach((element) => {
            try {
                element && element.unmount();
            } catch (e) {
                // The container is already gone - nothing left to unmount from.
            }
        });
        this._cardNumber = null;
        this._cardExpiry = null;
        this._cardCvc = null;
        if (this._mountedKind === 'card') {
            this.cardReady = false;
        }
    }

    /** As unmountCardFields, for the bank instrument, when the payer switches away from ACH. */
    resetBankInstrument() {
        this._bankStripe = null;
        this._bankIntentId = null;
        this._bankClientSecret = null;
        if (this._mountedKind === 'bank') {
            this.cardReady = false;
        }
    }

    /** As resetBankInstrument, for the UPI instrument, when the payer switches away from UPI. */
    resetUpiInstrument() {
        this._upiStripe = null;
        this._upiIntentId = null;
        this._upiClientSecret = null;
        if (this._mountedKind === 'upi') {
            this.cardReady = false;
        }
    }

    /* ---------------------------------------------------------------------------------------
     * Braintree - Hosted Fields for cards, the us-bank-account component for ACH
     *
     * Same shape as Authorize.Net's token flow: what the payer types goes into Braintree's own
     * iframes, a single-use nonce comes back, and one Apex call (authorizePayment for a card,
     * authorizeBankPayment for ACH) authorises and records it. No card or bank number is ever in
     * this document, and none is ever sent to Apex.
     * ------------------------------------------------------------------------------------- */

    _braintreeClient = null;
    _braintreeHostedFields = null;
    _braintreeUsBank = null;
    _braintreePortals = [];

    get isBraintree() {
        return this.gatewayName === 'Braintree';
    }

    /**
     * Gets the right Braintree instrument up for the picked chip. Idempotent on purpose: it is called
     * from every render, because the card boxes only exist once the surface has drawn them and are
     * thrown away whenever the payer switches to ACH and back - each of those needs a fresh mount.
     * A failed mount is remembered per kind and never retried by itself.
     */
    ensureBraintreeInstrumentFor(method) {
        const surface = this.template.querySelector('c-payforce-checkout-surface');
        if (!surface) {
            return;
        }
        const kind = method === 'ACH' ? 'braintree-bank' : 'braintree-card';
        if (this._mountInFlight || this._mountedKind === kind || this._attemptedKinds.has(kind + ':failed')) {
            return;
        }
        if (kind === 'braintree-card') {
            // All three, or none: a card cannot be taken with two of them on screen.
            const mounts = surface.stripeMountPoints();
            if (!mounts || !mounts.cardNumber || !mounts.cardExpiry || !mounts.cardCvc) {
                return;
            }
            this._mountInFlight = true;
            this.cardReady = false;
            this.mountBraintreeCard(mounts);
            return;
        }
        this._mountInFlight = true;
        this.cardReady = false;
        this.teardownBraintreeCard();
        this.prepareBraintreeBank();
    }

    /** One Braintree client per page: the client token is good for hours and creating it costs an Apex round trip. */
    async braintreeClient(braintree) {
        if (this._braintreeClient) {
            return this._braintreeClient;
        }
        const token = await prepareBraintreeCheckout({ linkToken: this.linkToken });
        if (!token || token.success !== true || !token.clientToken) {
            throw new Error((token && token.errorMessage) || CARD_UNAVAILABLE_MESSAGE);
        }
        this._braintreeClient = await braintree.client.create({ authorization: token.clientToken });
        return this._braintreeClient;
    }

    teardownBraintreeCard() {
        const fields = this._braintreeHostedFields;
        this._braintreeHostedFields = null;
        if (fields) {
            try {
                fields.teardown().catch(() => {});
            } catch (e) {
                // Already gone with its container - nothing left to tear down.
            }
        }
        this.destroyBraintreePortals();
    }

    /** Re-lays the portals over their boxes now and once the layout has had a moment to settle. */
    settleBraintreePortals() {
        const reposition = () => this._braintreePortals.forEach((portal) => portal.reposition());
        reposition();
        window.setTimeout(reposition, 150);
        window.setTimeout(reposition, 600);
    }

    /** Tears down the body portals the card fields were mounted into. Idempotent - each portal's own destroy() is. */
    destroyBraintreePortals() {
        this._braintreePortals.forEach((portal) => portal.destroy());
        this._braintreePortals = [];
    }

    /** Brings up the three card fields, each inside the surface's own labelled box. */
    async mountBraintreeCard(mounts) {
        this.instrumentPending = true;
        this.instrumentError = '';
        try {
            const braintree = await loadBraintreeJs();
            const client = await this.braintreeClient(braintree);
            this.teardownBraintreeCard();
            /*
             * Like PayPal's Card Fields, Hosted Fields' iframes do not stay inside a container that lives in a
             * component's DOM - under Lightning Web Security they land at the bottom of the page. So they mount
             * into plain body containers laid exactly over the three boxes; see createBodyPortal.
             */
            const portals = [
                createBodyPortal(mounts.cardNumber),
                createBodyPortal(mounts.cardExpiry),
                createBodyPortal(mounts.cardCvc)
            ];
            this._braintreePortals = portals;
            const fields = await braintree.hostedFields.create({
                client,
                styles: braintreeStyleFromTheme(mounts.cardNumber),
                fields: {
                    number: { container: portals[0].container, placeholder: '1234 1234 1234 1234' },
                    expirationDate: { container: portals[1].container, placeholder: 'MM / YY' },
                    cvv: { container: portals[2].container, placeholder: 'CVV' }
                }
            });
            fields.on('validityChange', (event) => {
                const state = (event && event.fields) || {};
                const broken = Object.keys(state).some((key) => state[key].isPotentiallyValid === false);
                this.instrumentError = broken ? 'Check your card details and try again.' : '';
            });
            this._braintreeHostedFields = fields;
            this._mountedKind = 'braintree-card';
            this.cardReady = true;
            // The "loading" line above the boxes disappears now; lay the fields over wherever the boxes settle.
            this.settleBraintreePortals();
        } catch (error) {
            this.destroyBraintreePortals();
            this._attemptedKinds.add('braintree-card:failed');
            this.instrumentError = this.payerSafeMessage(error && error.message) || CARD_UNAVAILABLE_MESSAGE;
        } finally {
            this.instrumentPending = false;
            this._mountInFlight = false;
        }
    }

    /** ACH has no boxes to mount - its fields are ours - so this only brings up the tokenizer. */
    async prepareBraintreeBank() {
        this.instrumentPending = true;
        this.instrumentError = '';
        try {
            const braintree = await loadBraintreeJs();
            const client = await this.braintreeClient(braintree);
            this._braintreeUsBank = await braintree.usBankAccount.create({ client });
            this._mountedKind = 'braintree-bank';
            this.cardReady = true;
        } catch (error) {
            this._attemptedKinds.add('braintree-bank:failed');
            this.instrumentError = this.payerSafeMessage(error && error.message) || CARD_UNAVAILABLE_MESSAGE;
        } finally {
            this.instrumentPending = false;
            this._mountInFlight = false;
        }
    }

    async commitBraintreePayment() {
        if (this.selectedMethod === 'ACH') {
            await this.commitBraintreeBank();
        } else {
            await this.commitBraintreeCard();
        }
    }

    async commitBraintreeCard() {
        if (!this._braintreeHostedFields) {
            this.errorMessage = CARD_UNAVAILABLE_MESSAGE;
            return;
        }
        const billing = this.billingDetails();
        this.errorMessage = '';
        this.busy = true;
        try {
            const payload = await this._braintreeHostedFields.tokenize(
                billing.name ? { cardholderName: billing.name } : {}
            );
            await this.authorizeBraintreeNonce(payload.nonce, false, billing);
        } catch (error) {
            this.errorMessage = this.braintreeErrorMessage(error);
        } finally {
            this.busy = false;
            this.razorpayAutoOpening = false;
        }
    }

    async commitBraintreeBank() {
        if (!this._braintreeUsBank) {
            this.errorMessage = CARD_UNAVAILABLE_MESSAGE;
            return;
        }
        const surface = this.template.querySelector('c-payforce-checkout-surface');
        const bank = (surface && surface.bankDetails()) || {};
        const billing = this.billingDetails();

        if (!bank.routingNumber || !bank.accountNumber) {
            this.errorMessage = 'Enter the bankâ€™s routing number and account number.';
            return;
        }
        const nameParts = (billing.name || '').split(/\s+/).filter(Boolean);
        if (nameParts.length < 2) {
            this.errorMessage = 'Enter the first and last name on the bank account.';
            return;
        }
        if (!bank.street || !bank.city || !/^[A-Za-z]{2}$/.test(bank.state || '') || !/^\d{5}$/.test(bank.zip || '')) {
            this.errorMessage = 'Enter the billing address for this bank account: street, city, 2-letter state and 5-digit ZIP.';
            return;
        }

        this.errorMessage = '';
        this.busy = true;
        try {
            const payload = await this._braintreeUsBank.tokenize({
                mandateText: bank.mandateText,
                bankDetails: {
                    routingNumber: bank.routingNumber,
                    accountNumber: bank.accountNumber,
                    accountType: bank.accountType || 'checking',
                    ownershipType: 'personal',
                    firstName: nameParts[0],
                    lastName: nameParts.slice(1).join(' '),
                    billingAddress: {
                        streetAddress: bank.street,
                        extendedAddress: '',
                        locality: bank.city,
                        region: bank.state.toUpperCase(),
                        postalCode: bank.zip
                    }
                }
            });
            await this.authorizeBraintreeNonce(payload.nonce, true, billing);
        } catch (error) {
            this.errorMessage = this.braintreeErrorMessage(error);
        } finally {
            this.busy = false;
            this.razorpayAutoOpening = false;
        }
    }

    /** One Apex round trip authorises, auto-captures (cards) and records - there is no separate confirm step. */
    async authorizeBraintreeNonce(nonce, isBank, billing) {
        const result = isBank
            ? await authorizeBankPayment({
                linkToken: this.linkToken,
                paymentMethodToken: nonce,
                payerName: billing.name || billing.customer || null,
                bankName: null
            })
            : await authorizePayment({ linkToken: this.linkToken, paymentMethodToken: nonce });
        if (result && result.success === true) {
            this.authorized = true;
            this.openReceipt(result.paymentId);
            return;
        }
        this.errorMessage = (result && this.payerSafeMessage(result.errorMessage)) || GENERIC_FAILURE_MESSAGE;
    }

    braintreeErrorMessage(error) {
        const code = error && error.code;
        if (code === 'HOSTED_FIELDS_FIELDS_EMPTY') {
            return 'Enter your card details.';
        }
        if (code === 'HOSTED_FIELDS_FIELDS_INVALID') {
            return 'Check your card details and try again.';
        }
        return this.payerSafeMessage(error && error.message) || GENERIC_FAILURE_MESSAGE;
    }

    /** As resetUpiInstrument, for the Apple Pay button, when the payer switches away from Apple Pay. */
    resetApplePayInstrument() {
        try {
            this._applePayButton && this._applePayButton.unmount();
        } catch (e) {
            // The container is already gone - nothing left to unmount from.
        }
        this._applePayStripe = null;
        this._applePayIntentId = null;
        this._applePayClientSecret = null;
        this._applePayButton = null;
        if (this._mountedKind === 'applepay') {
            this.cardReady = false;
        }
    }

    /**
     * Brings up the three card fields, each inside the surface's own labelled box.
     *
     * Split elements rather than one Payment Element: cardNumber, cardExpiry and cardCvc mount
     * separately, so the page lays them out as Card Number / MM-YY / CVV under our own labels and
     * in our own boxes. Each is still an iframe on Stripe's origin, so the card number never enters
     * this document - the layout is ours and the data is not.
     *
     * Every failure here is reported in the card block rather than under the button, because none is
     * something the payer did - a missing publishable key, a blocked script, an unreachable gateway -
     * and the button has not been pressed yet.
     */
    async mountCardFields(mounts) {
        this.instrumentPending = true;
        this.instrumentError = '';
        try {
            const intent = await preparePayment({
                linkToken: this.linkToken,
                instalments: this.hasEmiPlan ? this.selectionParameter : null
            });

            if (!intent || intent.success !== true || !intent.clientSecret || !intent.publishableKey) {
                this.instrumentError =
                    (intent && this.payerSafeMessage(intent.errorMessage)) || CARD_UNAVAILABLE_MESSAGE;
                this.instrumentPending = false;
                this._mountInFlight = false;
                return;
            }

            this._intentId = intent.intentId;
            this._clientSecret = intent.clientSecret;

            const Stripe = await loadStripeJs();
            this._stripe = Stripe(intent.publishableKey);
            /*
             * No clientSecret on the group, deliberately. Split card elements belong to the Card
             * flow, which confirms with stripe.confirmCardPayment(secret, ...) at pay time; passing
             * a secret here would put Elements into Payment Element mode, where the fields cannot be
             * taken apart at all.
             *
             * The appearance is read off the mount point, which already carries the page's own
             * --pf-* properties by inheritance - so Stripe renders its text in the merchant's font
             * and colours rather than in its own.
             */
            this._elements = this._stripe.elements({
                appearance: appearanceFromTheme(mounts.cardNumber)
            });

            this._cardNumber = this._elements.create('cardNumber', { showIcon: true });
            this._cardExpiry = this._elements.create('cardExpiry');
            // Stripe's own default placeholder is "CVC"; our label right above the box says "CVV" -
            // same three digits, two different names side by side read as a mismatch rather than
            // as the synonym they actually are.
            this._cardCvc = this._elements.create('cardCvc', { placeholder: 'CVV' });

            this._cardNumber.mount(mounts.cardNumber);
            this._cardExpiry.mount(mounts.cardExpiry);
            this._cardCvc.mount(mounts.cardCvc);

            // The mask clears only once all three have painted, so the boxes never sit half empty.
            let ready = 0;
            const fields = [this._cardNumber, this._cardExpiry, this._cardCvc];
            fields.forEach((element) => {
                element.on('ready', () => {
                    ready += 1;
                    if (ready >= fields.length) {
                        this.instrumentPending = false;
                        this.cardReady = true;
                        this._mountedKind = 'card';
                        this._mountInFlight = false;
                    }
                });
                element.on('change', (event) => {
                    // Stripe's own validation message, shown under the fields it belongs to.
                    this.instrumentError = (event && event.error && event.error.message) || '';
                });
            });
        } catch (error) {
            this.instrumentError = this.payerSafeMessage(error && error.message) || CARD_UNAVAILABLE_MESSAGE;
            this.instrumentPending = false;
            this._mountInFlight = false;
        }
    }

    /**
     * Brings up PayPal Card Fields, in the frame payforcePayPalFields hosts. On this page PayPal's SDK,
     * loaded by a component, is told the page is about:// and its field iframes never answer, so it runs
     * in an ordinary frame instead - see that component's header. Anything that stops the fields
     * appearing - the SDK not loading, a payer who is not eligible, a browser that will not run the
     * embedded fields, the frame timing out - degrades to PayPal's own checkout page rather than a dead
     * end, the same as the Community page does.
     */
    async mountPayPalCardFields(frame) {
        this.instrumentPending = true;
        this.instrumentError = '';
        try {
            if (!this.gatewayPublicKey) {
                this.instrumentError = CARD_UNAVAILABLE_MESSAGE;
                this.instrumentPending = false;
                this._mountInFlight = false;
                return;
            }

            await frame.start({
                clientId: this.gatewayPublicKey,
                currencyCode: this.currencyCode,
                createOrder: () => this.createPayPalCardOrder(),
                onApprove: (orderId) => this.handlePayPalReturn(orderId),
                onError: (message, rendered) => {
                    // Two genuinely different situations, told apart by whether the fields ever painted.
                    if (!rendered && !this.cardReady) {
                        if (this._payPalFallbackAttempted) {
                            return;
                        }
                        this._payPalFallbackAttempted = true;
                        this.instrumentPending = false;
                        this._mountInFlight = false;
                        this.fallBackToPayPalRedirect();
                        return;
                    }
                    this.errorMessage = this.payerSafeMessage(message) || GENERIC_FAILURE_MESSAGE;
                }
            });

            // handleCommit only needs something to submit; the frame runs the actual card submit.
            this._payPalCardField = { submit: (options) => frame.submit(options) };
            this.instrumentPending = false;
            this.cardReady = true;
            this._mountedKind = 'card';
            this._mountInFlight = false;
        } catch (error) {
            if (this._payPalFallbackAttempted) {
                return;
            }
            this._payPalFallbackAttempted = true;
            this.instrumentPending = false;
            this._mountInFlight = false;
            await this.fallBackToPayPalRedirect();
        }
    }
    /** Tears down every body portal this page has open. Idempotent - each portal's own destroy() is. */
    destroyPayPalPortals() {
        this._payPalPortals.forEach((portal) => portal.destroy());
        this._payPalPortals = [];
    }

    /**
     * The one DOM cleanup this page needs to do by hand - see payforceCheckout.js's own copy of
     * this comment for why.
     */
    disconnectedCallback() {
        this.destroyPayPalPortals();
        this.teardownBraintreeCard();
    }

    /**
     * PayPal Card Fields' own createOrder hook - see payforceCheckout.js's own copy for the full
     * reasoning. Identical here, calling this page's own createPayPalOrder import.
     */
    async createPayPalCardOrder() {
        const result = await createPayPalOrder({
            linkToken: this.linkToken,
            returnUrl: this.payPalReturnUrl(),
            channel: PAYPAL_CHANNEL_CARD
        });
        if (!result || result.success !== true || !result.orderId) {
            throw new Error(this.messageFromResult(result));
        }
        this._payPalPayerActionUrl = result.payerActionUrl || null;
        return result.orderId;
    }

    /**
     * Card Fields is not eligible for this payer/session. See payforceCheckout.js's own copy for
     * the full reasoning - identical here.
     */
    async fallBackToPayPalRedirect() {
        this.errorMessage = '';
        this.busy = true;
        try {
            const result = await createPayPalOrder({
                linkToken: this.linkToken,
                returnUrl: this.payPalReturnUrl(),
                channel: PAYPAL_CHANNEL_REDIRECT
            });
            if (result && result.success && result.approvalUrl) {
                window.location.href = result.approvalUrl;
                return;
            }
            this.instrumentError = (result && this.payerSafeMessage(result.errorMessage)) || CARD_UNAVAILABLE_MESSAGE;
        } catch (error) {
            this.instrumentError = this.payerSafeMessage(error && error.message) || CARD_UNAVAILABLE_MESSAGE;
        } finally {
            this.busy = false;
            this.razorpayAutoOpening = false;
        }
    }

    /**
     * Gets ACH ready to pay with - no Element and no mount, unlike every other instrument on this
     * page. See payforceCheckout.js's own copy of this comment for the full reasoning on why: Stripe's
     * hosted bank-account UI crashes under Lightning Web Security, and confirmUsBankAccountPayment is
     * Stripe's own documented way around it.
     */
    async prepareBankInstrument() {
        this.instrumentPending = true;
        this.instrumentError = '';
        try {
            const intent = await prepareBankPayment({
                linkToken: this.linkToken,
                instalments: this.hasEmiPlan ? this.selectionParameter : null
            });

            if (!intent || intent.success !== true || !intent.clientSecret || !intent.publishableKey) {
                this.instrumentError =
                    (intent && this.payerSafeMessage(intent.errorMessage)) || CARD_UNAVAILABLE_MESSAGE;
                this.instrumentPending = false;
                this._mountInFlight = false;
                return;
            }

            this._bankIntentId = intent.intentId;
            this._bankClientSecret = intent.clientSecret;

            const Stripe = await loadStripeJs();
            this._bankStripe = Stripe(intent.publishableKey);

            this.instrumentPending = false;
            this.cardReady = true;
            this._mountedKind = 'bank';
            this._mountInFlight = false;
        } catch (error) {
            this.instrumentError = this.payerSafeMessage(error && error.message) || CARD_UNAVAILABLE_MESSAGE;
            this.instrumentPending = false;
            this._mountInFlight = false;
        }
    }

    /**
     * Gets UPI ready to pay with - no Element and no mount, same posture as prepareBankInstrument
     * above and for the same reason: the VPA is a plain input of ours, not a gateway iframe, so
     * there is nothing here to mount, only a client secret to hold until the payer submits.
     */
    async prepareUpiInstrument() {
        this.instrumentPending = true;
        this.instrumentError = '';
        try {
            const intent = await prepareUpiPayment({
                linkToken: this.linkToken,
                instalments: this.hasEmiPlan ? this.selectionParameter : null
            });

            if (!intent || intent.success !== true || !intent.clientSecret || !intent.publishableKey) {
                this.instrumentError =
                    (intent && this.payerSafeMessage(intent.errorMessage)) || CARD_UNAVAILABLE_MESSAGE;
                this.instrumentPending = false;
                this._mountInFlight = false;
                return;
            }

            this._upiIntentId = intent.intentId;
            this._upiClientSecret = intent.clientSecret;

            const Stripe = await loadStripeJs();
            this._upiStripe = Stripe(intent.publishableKey);

            this.instrumentPending = false;
            this.cardReady = true;
            this._mountedKind = 'upi';
            this._mountInFlight = false;
        } catch (error) {
            this.instrumentError = this.payerSafeMessage(error && error.message) || CARD_UNAVAILABLE_MESSAGE;
            this.instrumentPending = false;
            this._mountInFlight = false;
        }
    }

    /** Stripe wants the merchant's amount as an integer in the currency's minor unit - see ZERO_DECIMAL_CURRENCIES. */
    minorUnitsForStripe(amount, currencyCode) {
        const code = (currencyCode || '').toUpperCase();
        const value = Number(amount) || 0;
        return ZERO_DECIMAL_CURRENCIES.has(code) ? Math.round(value) : Math.round(value * 100);
    }

    /**
     * Gets Apple Pay ready to pay with - see payforceCheckout.js's own copy of this comment for the
     * full reasoning, identical here including reusing preparePayment rather than a new endpoint.
     */
    async prepareApplePayInstrument(mountNode) {
        this.instrumentPending = true;
        this.instrumentError = '';
        try {
            const intent = await preparePayment({
                linkToken: this.linkToken,
                instalments: this.hasEmiPlan ? this.selectionParameter : null
            });

            if (!intent || intent.success !== true || !intent.clientSecret || !intent.publishableKey) {
                this.instrumentError =
                    (intent && this.payerSafeMessage(intent.errorMessage)) || CARD_UNAVAILABLE_MESSAGE;
                this.instrumentPending = false;
                this._mountInFlight = false;
                return;
            }

            this._applePayIntentId = intent.intentId;
            this._applePayClientSecret = intent.clientSecret;

            const Stripe = await loadStripeJs();
            this._applePayStripe = Stripe(intent.publishableKey);

            const currencyCode = (intent.currencyCode || this.currencyCode || 'USD').toUpperCase();
            const paymentRequest = this._applePayStripe.paymentRequest({
                country: COUNTRY_BY_CURRENCY[currencyCode] || 'US',
                currency: currencyCode.toLowerCase(),
                total: {
                    label: this.merchantName || 'Payment',
                    amount: this.minorUnitsForStripe(intent.amount, currencyCode)
                },
                requestPayerName: true,
                requestPayerEmail: false
            });

            const canPay = await paymentRequest.canMakePayment();
            if (!canPay || !canPay.applePay) {
                this.instrumentError = APPLE_PAY_UNAVAILABLE_MESSAGE;
                this.instrumentPending = false;
                this._mountInFlight = false;
                return;
            }

            const elements = this._applePayStripe.elements();
            const button = elements.create('paymentRequestButton', {
                paymentRequest,
                style: { paymentRequestButton: { type: 'default', theme: 'dark', height: '44px' } }
            });
            button.mount(mountNode);
            this._applePayButton = button;

            paymentRequest.on('paymentmethod', async (ev) => {
                try {
                    const result = await this._applePayStripe.confirmCardPayment(
                        this._applePayClientSecret,
                        { payment_method: ev.paymentMethod.id },
                        { handleActions: false }
                    );
                    if (result && result.error) {
                        ev.complete('fail');
                        this.errorMessage = this.payerSafeMessage(result.error.message) || GENERIC_FAILURE_MESSAGE;
                        return;
                    }
                    ev.complete('success');
                    const payerName = (ev.payerName || '').trim() || 'Apple Pay';
                    const confirmedId =
                        (result && result.paymentIntent && result.paymentIntent.id) || this._applePayIntentId;
                    await this.recordConfirmedPayment(confirmedId, payerName, 'Apple Pay');
                } catch (error) {
                    ev.complete('fail');
                    this.errorMessage = this.messageFromError(error);
                }
            });

            this.instrumentPending = false;
            this.cardReady = true;
            this._mountedKind = 'applepay';
            this._mountInFlight = false;
        } catch (error) {
            this.instrumentError = this.payerSafeMessage(error && error.message) || CARD_UNAVAILABLE_MESSAGE;
            this.instrumentPending = false;
            this._mountInFlight = false;
        }
    }

    /* ---------------------------------------------------------------------------------------
     * Taking the payment
     * ------------------------------------------------------------------------------------- */

    /**
     * The guard is not decoration: pfcommit can arrive from a double click landing inside the
     * cross-fade, or from a programmatic .click(). A second authorisation of the same link is
     * exactly the failure mode a payment page must not have.
     *
     * redirect: 'if_required' is what keeps the payer here. A card confirms in place and is recorded
     * immediately; a method that genuinely needs a bank page sends them out and back to return_url,
     * where connectedCallback picks the intent up again.
     */
    async handleCommit(event) {
        if (this.busy || this.authorized || !this.isValid) {
            return;
        }

        const detail = event && event.detail;
        if (detail && (detail.token || detail.error)) {
            await this.handleAuthorizeNetCommit(detail);
            return;
        }

        if (this.isBraintree) {
            await this.commitBraintreePayment();
            return;
        }

        if (this.isRazorpay) {
            await this.commitRazorpayPayment();
            return;
        }

        if (this.isPayPal) {
            await this.handlePayPalCommit();
            return;
        }

        if (this.selectedMethod === 'ACH') {
            await this.commitBankPayment();
            return;
        }

        if (this.selectedMethod === 'UPI') {
            await this.commitUpiPayment();
            return;
        }

        if (this.selectedMethod === 'Apple Pay') {
            /*
             * Apple Pay never confirms from here - see payforceCheckout.js's own copy of this
             * comment for why.
             */
            this.errorMessage = 'Use the Apple Pay button above to pay.';
            return;
        }

        if (!this._stripe || !this._cardNumber || !this._clientSecret) {
            this.errorMessage = CARD_UNAVAILABLE_MESSAGE;
            return;
        }

        /*
         * busy alone. The button's face follows from it inside c/payforceCheckoutSurface, which is
         * the only component that can address the button - a parent may not reach through a child's
         * shadowRoot under Lightning Web Security, and doing so threw silently here.
         */
        this.errorMessage = '';
        this.busy = true;

        try {
            /*
             * confirmCardPayment, not confirmPayment: the card lives in three split elements rather
             * than in one Payment Element, and this is the call that takes them. Only the number
             * element is named - Stripe pairs it with the expiry and CVC from the same group.
             *
             * The cardholder's name is ours to send: it was typed into one of our own inputs,
             * because a name is not card data.
             */
            const billing = this.billingDetails();
            const outcome = await this._stripe.confirmCardPayment(this._clientSecret, {
                payment_method: {
                    card: this._cardNumber,
                    billing_details: billing.name ? { name: billing.name } : {}
                },
                return_url: this.returnUrl()
            });

            if (outcome && outcome.error) {
                /*
                 * A declined card or an incomplete field. Stripe's message is written for payers and
                 * is the useful one, but it still passes the same gate every outside-sourced string
                 * does before it reaches the page.
                 */
                this.errorMessage = this.payerSafeMessage(outcome.error.message) || GENERIC_FAILURE_MESSAGE;
                return;
            }

            const intentId = (outcome && outcome.paymentIntent && outcome.paymentIntent.id) || this._intentId;
            await this.recordConfirmedPayment(intentId, billing.name || billing.customer, this.selectedMethod);
        } catch (error) {
            this.errorMessage = this.messageFromError(error);
        } finally {
            this.busy = false;
            this.razorpayAutoOpening = false;
        }
    }

    /**
     * The Razorpay half of handleCommit - see payforceCheckout.js's own copy for the full reasoning.
     * The payer pays inside Razorpay's window, opened over this page; the order it is opened for is made
     * on the server from this link, and what comes back is only a claim until confirmRazorpayPayment has
     * checked it against Razorpay.
     */
    async commitRazorpayPayment() {
        const billing = this.billingDetails();
        this.errorMessage = '';
        this.busy = true;
        let paid = null;
        try {
            const order = await prepareRazorpayCheckout({ linkToken: this.linkToken });
            if (!order || order.success !== true || !order.orderId) {
                this.errorMessage = (order && this.payerSafeMessage(order.errorMessage)) || GENERIC_FAILURE_MESSAGE;
                return;
            }

            paid = await this.openRazorpayWindow(order, billing);
            if (!paid) {
                // Closed without paying: nothing was taken, and the button is live again.
                return;
            }
            const result = await confirmRazorpayPayment({
                linkToken: this.linkToken,
                razorpayOrderId: paid.razorpay_order_id,
                razorpayPaymentId: paid.razorpay_payment_id,
                razorpaySignature: paid.razorpay_signature,
                payerName: billing.name || billing.customer || null
            });
            if (result && result.success === true) {
                this.authorized = true;
                this.openReceipt(result.paymentId);
                return;
            }
            this.errorMessage = (result && this.payerSafeMessage(result.errorMessage)) || GENERIC_FAILURE_MESSAGE;
        } catch (error) {
            // The payer may already have paid: say so, with the reference, rather than inviting a second payment.
            this.errorMessage = paid && paid.razorpay_payment_id
                ? `We could not confirm your payment just now. If money left your account, please do not pay again - contact the merchant and quote ${paid.razorpay_payment_id}.`
                : this.messageFromError(error);
        } finally {
            this.busy = false;
            this.razorpayAutoOpening = false;
        }
    }

    /**
     * Opens Razorpay's window and settles with what the payer did: the payment it reports on success, or
     * null when they closed it. A payment that FAILS inside the window is not the end - Razorpay lets the
     * payer retry or pick another method there - so it is remembered and only reported if they then close
     * the window without paying.
     */
    async openRazorpayWindow(order, billing) {
        const modal = this.template.querySelector('c-payforce-razorpay-modal');
        if (!modal) {
            throw new Error('Razorpay Checkout modal is unavailable.');
        }
        const options = {
            key: order.keyId,
            order_id: order.orderId,
            name: this.merchantName || undefined,
            description: this.invoiceReference || undefined,
            prefill: { name: billing.name || billing.customer || undefined },
            theme: { color: this.razorpayAccent() },
            method: this.razorpayMethodOptions()
        };
        const outcome = await modal.open(options);
        if (!outcome || !outcome.response) {
            if (outcome && outcome.failureMessage) {
                this.errorMessage = this.payerSafeMessage(outcome.failureMessage) || GENERIC_FAILURE_MESSAGE;
            }
            return null;
        }
        return outcome.response;
    }

    /** The merchant's accent colour for Razorpay's window, only if it is a plain #rrggbb value. */
    razorpayAccent() {
        const accent = this.design && this.design.theme && this.design.theme.accent;
        return typeof accent === 'string' && /^#[0-9a-fA-F]{6}$/.test(accent) ? accent : undefined;
    }

    /**
     * Razorpay Checkout's `method` option from the chips the merchant has switched on in Config Hub.
     * Credit and Debit Card are one switch there. Undefined when nothing usable is known, which leaves
     * Razorpay's own defaults - everything the account offers.
     */
    razorpayMethodOptions() {
        const enabled = new Set(this.paymentMethods || []);
        const on = (...names) => names.some((name) => enabled.has(name));
        const options = {
            card: on('Credit Card', 'Debit Card'),
            upi: on('UPI'),
            netbanking: on('Net Banking'),
            wallet: on('Wallets', 'Wallet'),
            paylater: on('Pay Later')
        };
        return Object.values(options).some(Boolean) ? options : undefined;
    }

    /**
     * The PayPal half of handleCommit, once Card Fields is mounted - see payforceCheckout.js's own
     * copy of this method for the full reasoning. Identical here: submit() is the SDK's own entry
     * point, and the capture/receipt happen in handlePayPalReturn either way.
     */
    async handlePayPalCommit() {
        if (!this._payPalCardField) {
            this.errorMessage = CARD_UNAVAILABLE_MESSAGE;
            return;
        }
        const surface = this.template.querySelector('c-payforce-checkout-surface');
        const billing = (surface && surface.billingDetails()) || { name: '', customer: '' };

        this.errorMessage = '';
        this.busy = true;
        try {
            await this._payPalCardField.submit(billing.name ? { cardholderName: billing.name } : undefined);
        } catch (error) {
            let message = this.messageFromError(error);
            // UNVERIFIED - see payforceCheckout.js's own copy of this comment for the full reasoning.
            if (this._payPalPayerActionUrl) {
                message += ' You can also complete verification directly at: ' + this._payPalPayerActionUrl;
            }
            this.errorMessage = message;
        } finally {
            this.busy = false;
            this.razorpayAutoOpening = false;
        }
    }

    /**
     * Takes the money once the payer has approved a PayPal payment - reached from connectedCallback
     * on a return trip, or directly from Card Fields' own onApprove when the payer never left this
     * page. See payforceCheckout.js's own copy for the full reasoning.
     */
    async handlePayPalReturn(payPalOrderId) {
        this.errorMessage = '';
        this.busy = true;
        try {
            const result = await capturePayPalOrder({ linkToken: this.linkToken, payPalOrderId });
            if (result && result.success === true) {
                this.authorized = true;
                this.openReceipt(result.paymentId);
                return;
            }
            this.errorMessage = (result && this.payerSafeMessage(result.errorMessage)) || GENERIC_FAILURE_MESSAGE;
        } catch (error) {
            this.errorMessage = this.messageFromError(error);
        } finally {
            this.busy = false;
            this.razorpayAutoOpening = false;
        }
    }

    /**
     * The Authorize.Net half of handleCommit - see payforceCheckout.js's own copy of this method for
     * the full reasoning. authorizePayment is one Apex round trip that authorises, attempts auto-
     * capture and records the Payment__c, so there is no separate confirm step to call here either.
     */
    async handleAuthorizeNetCommit(detail) {
        if (detail.error) {
            this.errorMessage = this.payerSafeMessage(detail.error) || GENERIC_FAILURE_MESSAGE;
            return;
        }

        this.errorMessage = '';
        this.busy = true;
        try {
            // detail.bank is set only when the payer picked ACH - see payforceCheckout.js's copy of this
            // for why a bank debit is its own Apex method. A card is exactly as before.
            const result = detail.bank
                ? await authorizeBankPayment({
                    linkToken: this.linkToken,
                    paymentMethodToken: detail.token,
                    payerName: this.billingDetails().name || this.billingDetails().customer || null,
                    bankName: detail.bank.bankName || null
                })
                : await authorizePayment({ linkToken: this.linkToken, paymentMethodToken: detail.token });
            if (result && result.success === true) {
                this.authorized = true;
                this.openReceipt(result.paymentId);
                return;
            }
            this.errorMessage = (result && this.payerSafeMessage(result.errorMessage)) || GENERIC_FAILURE_MESSAGE;
        } catch (error) {
            this.errorMessage = this.messageFromError(error);
        } finally {
            this.busy = false;
            this.razorpayAutoOpening = false;
        }
    }

    /** The ACH half of handleCommit - see payforceCheckout.js's own copy of this comment for why. */
    async commitBankPayment() {
        if (!this._bankStripe || !this._bankClientSecret) {
            this.errorMessage = CARD_UNAVAILABLE_MESSAGE;
            return;
        }

        const surface = this.template.querySelector('c-payforce-checkout-surface');
        const bank = (surface && surface.bankDetails()) || { routingNumber: '', accountNumber: '', email: '' };
        const billing = this.billingDetails();

        if (!bank.routingNumber || !bank.accountNumber) {
            this.errorMessage = 'Enter the bankâ€™s routing number and account number.';
            return;
        }
        if (!billing.name) {
            this.errorMessage = 'Enter the name on the bank account.';
            return;
        }

        this.errorMessage = '';
        this.busy = true;

        try {
            /*
             * Raced against a timeout, unlike every other Stripe.js call on this page.
             *
             * confirmUsBankAccountPayment has been observed to never settle at all - neither
             * resolving nor rejecting - under this org's Lightning Web Security, the same platform
             * restriction documented on prepareBankInstrument's header. Without this race a payer
             * would be left staring at a spinner with no way out; with it they get an honest, if
             * unhelpful, failure instead of an indefinitely stuck button.
             */
            const outcome = await Promise.race([
                this._bankStripe.confirmUsBankAccountPayment(this._bankClientSecret, {
                    payment_method: {
                        billing_details: {
                            name: billing.name,
                            email: bank.email || undefined
                        },
                        us_bank_account: {
                            routing_number: bank.routingNumber,
                            account_number: bank.accountNumber,
                            account_holder_type: 'individual'
                        }
                    }
                }),
                new Promise((resolve) => {
                    setTimeout(
                        () => resolve({ error: { message: 'The bank could not be reached. Please try again shortly.' } }),
                        15000
                    );
                })
            ]);

            if (outcome && outcome.error) {
                this.errorMessage = this.payerSafeMessage(outcome.error.message) || GENERIC_FAILURE_MESSAGE;
                return;
            }

            const intentId = (outcome && outcome.paymentIntent && outcome.paymentIntent.id) || this._bankIntentId;
            await this.recordConfirmedPayment(intentId, billing.name, this.selectedMethod);
        } catch (error) {
            this.errorMessage = this.messageFromError(error);
        } finally {
            this.busy = false;
            this.razorpayAutoOpening = false;
        }
    }

    /**
     * The UPI half of handleCommit - see payforceCheckout.js's own copy of this comment for why.
     *
     * The payer approves this in their own UPI app, off this page entirely, so confirmUpiPayment can
     * legitimately take up to five minutes to resolve (Stripe's own documented ceiling) rather than
     * the few seconds every other confirm call here takes. The race below is sized for that, not for
     * the 15-second "is Lightning Web Security blocking this" check commitBankPayment uses - a UPI
     * payer who is genuinely still approving on their phone at the 15-second mark is not stuck, and
     * must not be told they are.
     */
    async commitUpiPayment() {
        if (!this._upiStripe || !this._upiClientSecret) {
            this.errorMessage = CARD_UNAVAILABLE_MESSAGE;
            return;
        }

        const surface = this.template.querySelector('c-payforce-checkout-surface');
        const upi = (surface && surface.upiDetails()) || { address: '' };
        const billing = this.billingDetails();

        if (!billing.name) {
            this.errorMessage = 'Enter your name.';
            return;
        }
        if (!upi.address || upi.address.length < 3) {
            this.errorMessage = 'Enter your street address.';
            return;
        }

        this.errorMessage = '';
        this.busy = true;

        try {
            // Stripe's UPI takes no typed UPI ID: the payer scans a QR code or opens their UPI app.
            // billing_details.address.line1 is the one extra field Stripe requires for UPI.
            // handleActions is false because Stripe.js would draw its own QR modal by inserting into
            // document.body, which Lightning Web Security refuses - so the QR is drawn by the surface
            // and the intent is polled until the payer approves.
            const outcome = await this._upiStripe.confirmUpiPayment(
                this._upiClientSecret,
                {
                    payment_method: {
                        billing_details: {
                            name: billing.name,
                            address: { line1: upi.address, country: 'IN' }
                        },
                        upi: {}
                    }
                },
                { handleActions: false }
            );

            if (outcome && outcome.error) {
                this.errorMessage = this.payerSafeMessage(outcome.error.message) || GENERIC_FAILURE_MESSAGE;
                return;
            }

            let intent = outcome && outcome.paymentIntent;
            const action = intent && intent.next_action && intent.next_action.upi_handle_redirect_or_display_qr_code;
            if (intent && intent.status === 'requires_action' && action) {
                const qr = action.qr_code || {};
                this.upiQr = { imageUrl: qr.image_url_png, payUrl: action.hosted_instructions_url };
                const deadline = qr.expires_at ? qr.expires_at * 1000 : Date.now() + 300000;
                while (Date.now() < deadline && intent && ['requires_action', 'processing'].includes(intent.status)) {
                    // eslint-disable-next-line no-await-in-loop
                    await new Promise((resolve) => setTimeout(resolve, 3000));
                    // eslint-disable-next-line no-await-in-loop
                    const polled = await this._upiStripe.retrievePaymentIntent(this._upiClientSecret);
                    if (polled && polled.paymentIntent) {
                        intent = polled.paymentIntent;
                    }
                }
                this.upiQr = undefined;
            }

            if (!intent || intent.status !== 'succeeded') {
                this.errorMessage = intent && intent.status === 'requires_action'
                    ? 'We did not hear back from your UPI app in time. Please try again.'
                    : GENERIC_FAILURE_MESSAGE;
                return;
            }

            await this.recordConfirmedPayment(intent.id || this._upiIntentId, billing.name, this.selectedMethod);
        } catch (error) {
            this.errorMessage = this.messageFromError(error);
        } finally {
            this.upiQr = undefined;
            this.busy = false;
        }
    }

    /* ---------------------------------------------------------------------------------------
     * ACH microdeposit verification
     * ------------------------------------------------------------------------------------- */

    handleVerificationCodeInput(event) {
        this.verificationCode = event.target.value;
    }

    get verifyDisabled() {
        return this.busy || String(this.verificationCode || '').trim().length !== 6;
    }

    get hasVerificationError() {
        return this.verificationError.length > 0;
    }

    /**
     * Verifies the descriptor code Stripe sent to the payer's bank statement, and finishes the
     * payment entirely on this page - see payforceCheckout.js's own copy of this comment for the
     * full reasoning on why, including why this is never followed by a second confirmPayment call.
     */
    async submitVerificationCode() {
        if (!this._bankStripe || !this._bankClientSecret || this.verifyDisabled) {
            return;
        }
        this.verificationError = '';
        this.busy = true;
        try {
            const outcome = await this._bankStripe.verifyMicrodepositsForPayment(this._bankClientSecret, {
                descriptor_code: this.verificationCode.trim().toUpperCase()
            });
            if (outcome && outcome.error) {
                this.verificationError = this.payerSafeMessage(outcome.error.message) || GENERIC_FAILURE_MESSAGE;
                return;
            }
            this.verificationPending = false;
            this.authorized = true;
            this.openReceipt(this._pendingPaymentId);
        } catch (error) {
            this.verificationError = this.messageFromError(error);
        } finally {
            this.busy = false;
            this.razorpayAutoOpening = false;
        }
    }

    /** What the payer typed into the fields that are ours rather than Stripe's. */
    billingDetails() {
        const surface = this.template.querySelector('c-payforce-checkout-surface');
        return (surface && surface.billingDetails()) || { name: '', customer: '' };
    }

    /**
     * Hands a confirmed intent to Apex, which asks Stripe what actually happened and records only
     * that. Shared by the in-place path and the return-from-redirect path, so a payment is written
     * exactly one way however the payer got here.
     */
    async recordConfirmedPayment(intentId, payerName, methodType) {
        const result = await confirmPayment({
            linkToken: this.linkToken,
            intentId,
            instalments: this.instalmentsFromUrl() || (this.hasEmiPlan ? this.selectionParameter : null),
            /*
             * The in-place path hands over a freshly-typed name; the return-from-redirect path
             * (confirmReturn, below) calls this with no second argument at all, because the page has
             * reloaded and the form is gone by then - it falls back to the name returnUrl stashed in
             * the address bar before the payer left, the same way the instalment selection does.
             */
            payerName: payerName || this.payerNameFromUrl(),
            // Same reasoning, same fallback, for which chip was selected.
            methodType: methodType || this.methodTypeFromUrl()
        });

        /*
         * ACH microdeposit verification. Apex has already recorded a Pending payment and confirmed
         * with Stripe that this is genuinely where the payer needs to go next - see
         * PayForceCheckoutControllerGuest.pendingVerification. Checked before result.success: this
         * is neither the ordinary success path (nothing is authorised yet) nor a failure (nothing
         * was declined) - see submitVerificationCode's own header on why this stays on our own page
         * rather than sending the payer to Stripe's.
         */
        if (result && result.redirectUrl) {
            this._pendingPaymentId = result.paymentId;
            this.verificationHostedUrl = result.redirectUrl;
            this.verificationPending = true;
            return;
        }

        if (result && result.success === true) {
            this.authorized = true;
            this.openReceipt(result.paymentId);
            return;
        }
        this.errorMessage = this.messageFromResult(result);
    }

    /**
     * Opens the receipt overlay right after a payment confirms.
     *
     * Reads through PayForceCheckoutControllerGuest.getReceipt - a dedicated method on this same
     * class, not PayForceMyPaymentsController or PayForceTransactionController, both of which are
     * `with sharing` and unreachable by an unauthenticated caller. It is gated by the link token
     * exactly as every other method here is: the payment must belong to the same link the token
     * resolves to, so a guessed payment id alone reaches nothing.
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
        /*
         * Retried a few times, patiently, when Apex reports the payment as not found rather than
         * throwing - see payforceCheckout.js's own copy of this comment for the full reasoning.
         * Reaching this path at all means a payment was just recorded by this same session moments
         * earlier; "not valid" this soon after almost certainly means a read caught up a beat behind
         * the write (or, for ACH just past microdeposit verification, behind the webhook that
         * settles it) rather than a payment that genuinely does not exist.
         */
        const attempts = 4;
        const delayMs = 1500;
        try {
            for (let attempt = 1; attempt <= attempts; attempt++) {
                this.receiptData = await getReceipt({ linkToken: this.linkToken, paymentId });
                if (this.receiptData && this.receiptData.valid !== false) {
                    break;
                }
                if (attempt >= attempts) {
                    // Deliberately does not say the payment succeeded - see payforceCheckout.js's
                    // own copy of this comment for why.
                    this.receiptData = {
                        ...this.receiptData,
                        invalidReason:
                            'Your bank verification is complete and the payment is being processed. ' +
                            'Check back shortly for the final status.'
                    };
                } else {
                    await new Promise((resolve) => setTimeout(resolve, delayMs));
                }
            }
        } catch (e) {
            this.receiptError = this.messageFromError(e);
        } finally {
            this.receiptLoading = false;
        }
    }

    handleReceiptClosed() {
        this.receiptData = null;
        this.receiptError = undefined;
    }

    /**
     * Finishes a payer who has come back from a redirect-based method.
     *
     * Unlike the Community page there is no forward to the site home afterwards. Home is My
     * Payments, which requires a login; a guest has no account, so ending a successful payment at a
     * sign-in prompt would be the one thing worse than staying put.
     */
    async confirmReturn(intentId) {
        this.busy = true;
        this.errorMessage = '';
        try {
            await this.recordConfirmedPayment(intentId);
        } catch (error) {
            this.errorMessage = this.messageFromError(error);
        } finally {
            this.busy = false;
            this.clearReturnParams();
        }
    }

    /**
     * As returnUrl, for PayPal specifically - see payforceCheckout.js's own copy for the full
     * reasoning on why its own token/PayerID must be stripped before a fresh order is opened.
     */
    payPalReturnUrl() {
        const url = new URL(this.returnUrl());
        url.searchParams.delete('token');
        url.searchParams.delete('PayerID');
        url.searchParams.delete('c__paypal');
        url.searchParams.delete('c__paypalcancelled');
        return url.toString();
    }

    /** Where a redirect-based method should send the payer back to: exactly the URL they are on. */
    returnUrl() {
        const url = new URL(window.location.href);
        // Stripe appends payment_intent and its client secret on the way back; a previous attempt's
        // must not still be here, or a refresh would confirm against a stale one.
        url.searchParams.delete('payment_intent');
        url.searchParams.delete('payment_intent_client_secret');
        url.searchParams.delete('redirect_status');
        url.searchParams.delete('c__emi');
        url.searchParams.delete('c__payer');
        url.searchParams.delete('c__method');
        /*
         * The ticked instalments ride back on the return URL, because the page that records them is
         * this one loading fresh - the selection in memory is gone by then. It is a claim, not an
         * instruction: Apex checks it against the money Stripe says it took before settling anything.
         */
        if (this.hasEmiPlan && this.selectionParameter) {
            url.searchParams.set('c__emi', this.selectionParameter);
        }
        /*
         * The payer's name rides back the same way, for the same reason: a redirect-based method
         * reloads this page, and whatever was typed into the form is gone by the time confirmReturn
         * runs. It is a display label recorded on the payment, never trusted as an instruction, so a
         * payer editing it in the address bar costs nothing worse than an inaccurate label.
         */
        const billing = this.billingDetails();
        const payerName = billing.name || billing.customer;
        if (payerName) {
            url.searchParams.set('c__payer', payerName);
        }
        // The selected chip rides back the same way and for the same reason.
        if (this.selectedMethod) {
            url.searchParams.set('c__method', this.selectedMethod);
        }
        return url.toString();
    }

    /** Takes the intent out of the address bar so a refresh does not replay the confirmation. */
    clearReturnParams() {
        try {
            const url = new URL(window.location.href);
            url.searchParams.delete('payment_intent');
            url.searchParams.delete('payment_intent_client_secret');
            url.searchParams.delete('redirect_status');
            window.history.replaceState({}, '', url.toString());
        } catch (e) {
            // Cosmetic only. A browser that refuses this loses nothing that matters.
        }
    }


    get hasError() {
        return this.errorMessage.length > 0;
    }

    /* ---------------------------------------------------------------------------------------
     * Turning failures into something a payer can read
     * ------------------------------------------------------------------------------------- */

    messageFromResult(result) {
        const safe = result ? this.payerSafeMessage(result.errorMessage) : null;
        return safe === null ? GENERIC_FAILURE_MESSAGE : safe;
    }

    /**
     * Unwraps the several shapes an Apex or transport error arrives in. Never surfaces a stack trace
     * or a class name to a payer - every candidate goes through the same gate.
     */
    messageFromError(error) {
        if (!error) {
            return GENERIC_FAILURE_MESSAGE;
        }
        const candidates = [];
        const body = error.body;
        if (body) {
            candidates.push(body.message);
            if (Array.isArray(body) && body.length > 0 && body[0]) {
                candidates.push(body[0].message);
            }
        }
        candidates.push(error.message);

        for (let index = 0; index < candidates.length; index++) {
            const safe = this.payerSafeMessage(candidates[index]);
            if (safe !== null) {
                return safe;
            }
        }
        return GENERIC_FAILURE_MESSAGE;
    }

    /**
     * THE GATE ON TEXT THAT CAME FROM OUTSIDE THIS COMPONENT.
     *
     * Everything rendered into an error started life somewhere else: a gateway's HTTP response body,
     * or an Apex exception message. This page is served to anonymous payers, so none of it is
     * printed until it looks like a sentence a human would want to read.
     *
     * The digit-run test is the one that matters most. A card number can only reach this page by way
     * of a gateway echoing the request it was sent, and the platform's hard rule is that a PAN is
     * never displayed, logged or transmitted - so a PAN-shaped run is refused on sight.
     *
     * @returns {string|null} the normalised message, or null when it must not be shown
     */
    payerSafeMessage(value) {
        if (typeof value !== 'string') {
            return null;
        }
        // Collapse whitespace first: a body arrives with newlines and indentation, and a multi-line
        // block under the button would not read as one inline message anyway.
        const text = value.trim().replace(/\s+/g, ' ');

        if (text.length === 0 || text.length > MAX_DISPLAYED_MESSAGE_LENGTH) {
            return null;
        }
        if (!HAS_LETTER.test(text)) {
            return null;
        }
        if (UNSAFE_MESSAGE_CHARACTERS.test(text) || DIGIT_RUN.test(text)) {
            return null;
        }
        return text;
    }
}