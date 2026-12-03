/**
 * payforceCheckoutSurface
 * =======================
 * THE checkout, drawn once, for all three places it appears:
 *
 *   - the Community checkout page  (payforceCheckout)
 *   - the Guest checkout page      (payforceGuestCheckout)
 *   - the Config Hub Live Portal preview, with designMode set
 *
 * WHY IT EXISTS
 *   The preview and the checkout used to be two independent renderings of the same configuration,
 *   and they had drifted badly: the preview drew a header, a footer, a logo, a background image and
 *   a font size the checkout ignored, plus card-number, expiry, CVV and name fields that a
 *   Stripe-backed checkout can never have; the checkout drew an invoice reference and a due date the
 *   preview never showed. A merchant designed one page and shipped another.
 *
 *   Putting both behind this component makes "the preview matches the checkout" a property of the
 *   code rather than a promise. There is one template, one set of getters, one ordering rule. The
 *   appearance comes from PayForceCheckoutDesign, which is likewise the single Apex resolver for
 *   both sides.
 *
 * WHAT designMode CHANGES, AND WHAT IT DOES NOT
 *   It turns on the drag handles, substitutes sample figures for a real link's, and draws the pay
 *   button rather than mounting a live one. It changes NOTHING about layout, colour, typography,
 *   chrome or row order - if it did, the preview would be lying again.
 *
 *   Stripe is deliberately not loaded in designMode. A merchant arranging a layout must not create
 *   live PaymentIntents just by opening the Config Hub.
 *
 * WHO OWNS WHAT
 *   This component renders and reports. It holds no link token, calls no Apex and talks to no
 *   gateway: the two checkout pages own all of that and pass results in. Every payer action leaves
 *   as an event (pfcommit, pfinstalments) so the owning page stays the only thing that can move
 *   money. designMode's reordering leaves as pforder for the Config Hub to persist.
 */
import { LightningElement, api } from 'lwc';

/** Shipped order, and the fallback when the design carries none. Mirrors PayForceCheckoutDesign. */
/** The chips that mean "type a card" for a guest on PayPal - see resolvedMethods. */
const PAYPAL_CARD_METHODS = new Set(['Credit Card', 'Debit Card']);

const DEFAULT_SECTIONS = ['header', 'card', 'footer'];
const DEFAULT_ROWS = [
    'merchant', 'amount', 'meta', 'emi', 'customer', 'methods',
    'cardnumber', 'expiry', 'name', 'button', 'disclaimer'
];

/** Sample figures for designMode, so a merchant sees a realistic page with no link to read. */
const SAMPLE = {
    merchantName: 'Your merchant',
    amount: 1250,
    currencyCode: 'USD',
    invoiceReference: 'PR-01042',
    /*
     * A due date, not a blank. Without one the preview drew an Invoice on its own while the real
     * checkout drew Invoice AND Due Date beside it - a row the merchant never saw while designing.
     * Thirty days out, computed rather than fixed, so the sample never reads as already overdue.
     */
    dueDays: 30,
    methods: ['Credit Card', 'UPI', 'Apple Pay']
};

const DISCLAIMER_LIVE =
    'Card details are entered in the gateway’s own secure fields, embedded in this page. ' +
    'This page never receives, stores or transmits a card number.';
/*
 * Not DISCLAIMER_LIVE's wording: Authorize.Net's fields are drawn by this page rather than by the
 * gateway's own iframe, so "this page never receives a card number" would not be true of them. What
 * is true is that the number goes straight to Authorize.Net and is never stored here.
 */
const DISCLAIMER_AUTHORIZE_NET =
    'Card details are sent securely and directly to the payment gateway. ' +
    'They are never stored on this site.';
/*
 * The bank version also carries the authorisation a debit needs: the payer is agreeing to have this
 * account debited, which is not implied by pressing a button labelled "Pay securely".
 */
const DISCLAIMER_AUTHORIZE_NET_BANK =
    'By paying you authorise a one-time debit of the amount shown from this bank account. ' +
    'Bank details are sent securely and directly to the payment gateway and are never stored on this site.';
const CONFIRMATION_AUTHORIZE_NET_BANK =
    'Your bank payment has been submitted. It usually takes a few business days to clear.';
/** Shown, with the button disabled, when the merchant has switched every payment method off in Config Hub. */
const NO_METHODS_MESSAGE = 'No payment methods are available right now. Please contact the merchant.';
const DISCLAIMER_DESIGN = 'Preview only. No card data is collected here.';
/*
 * Was "You'll be sent to PayPal..." while PayPal was a pure redirect. Card Fields collects the
 * card on this page now, the same as Stripe and Authorize.Net - the payer is only ever sent
 * elsewhere for a 3-D Secure bank challenge, which is occasional, not the ordinary path, so the
 * disclaimer leads with what is true every time rather than with that exception.
 */
/* Razorpay's payer pays in Razorpay's own window, opened over this page - nothing is typed into this page. */
const DISCLAIMER_RAZORPAY =
    'Your payment is taken in Razorpay’s own secure window. This site never receives, stores or transmits ' +
    'your card or account details.';
const DISCLAIMER_PAYPAL =
    'Your card is processed directly by PayPal. This site never receives, stores or transmits ' +
    'your card number.';

export default class PayforceCheckoutSurface extends LightningElement {
    /* ---------------------------------------------------------------------------------------
     * Inputs
     * ------------------------------------------------------------------------------------- */

    /** PayForceCheckoutDesign.Surface. The whole appearance: theme, chrome, typography, order. */
    @api design;

    /** True in the Config Hub. See WHAT designMode CHANGES above. */
    @api designMode = false;

    /* The payment being taken. Ignored in designMode, which uses SAMPLE instead. */
    @api merchantName;
    @api amount;
    @api currencyCode;
    @api invoiceReference;
    @api dueDate;
    /** The moment the link stops working: the real pay-by time, shown with the payer's own time zone. */
    @api expiresOn;

    /** Enabled method labels, from Payment_Method__c. Same list the preview and checkout both show. */
    @api methods;

    /*
     * Which gateway this merchant is on, and the two values Accept.js needs in the payer's own
     * browser - see PayForceCheckoutController.CheckoutContext for why neither is a secret. Null
     * (Stripe's own mount points render) unless the gateway is actually Authorize.Net.
     */
    @api gatewayName;
    @api gatewayPublicKey;
    @api gatewayEnvironment;
    @api authorizeNetApiLoginId;

    /* The instalment plan, when the link carries one. */
    @api emiMonths;
    @api emiPrincipal;
    @api emiMonthlyAmount;
    @api emiFinalAmount;
    @api emiTotalPayable;
    @api emiTotalInterest;
    @api emiInterestRate;
    @api emiNoCost = false;
    @api emiInstalments;
    @api selectedInstalments;
    /**
     * Whether this page offers Auto Pay EMI at all. False (and never set) on the Guest checkout,
     * which has no Apex method to act on the checkbox and no saved card to attach one to - a payer
     * with no account has nothing for Stripe to charge unattended next month. Only the Community
     * checkout sets this, because only PayForceCheckoutController has preparePaymentWithAutoPay /
     * confirmPaymentWithAutoPay to answer it.
     */
    @api autoPayAvailable = false;
    /** Whether the payer has ticked "Automatically pay my remaining EMI instalments". Parent-owned,
     *  like selectedInstalments above - this component only reflects and reports it. */
    @api autoPayEmi = false;
    /** What the next automatic charge would be, formatted for the note under the checkbox. */
    @api autoPayNextAmount = '';
    @api autoPayNextDate = '';

    /* In-flight state, owned by the page and reported here. */
    @api busy = false;
    @api authorized = false;
    @api errorMessage = '';
    @api instrumentError = '';
    /** True while Elements is being brought up, so the mask covers the mount rather than a gap. */
    @api instrumentPending = false;

    /**
     * What the authorized block says once payment goes through. Defaulted to the wording that has
     * always applied here - an authorised, not-yet-captured card hold - so every existing caller
     * (Guest, Community, the Config Hub preview) keeps reading exactly what it always has. A
     * recurring link is the one case where that sentence is wrong (there is no capture step to
     * describe), so payforceCheckout.js overrides it only for that link kind.
     */
    @api confirmationMessage = 'The amount above is authorised and held. It has not been captured yet.';

    /* ---------------------------------------------------------------------------------------
     * The mount point, handed back to the owning page
     * ------------------------------------------------------------------------------------- */

    /**
     * Where the owning page should mount Stripe Elements.
     *
     * Exposed rather than mounted here because this component must not talk to a gateway - see WHO
     * OWNS WHAT. The page asks for the node, mounts into it, and keeps every decision about money.
     *
     * @returns {Element|null} the lwc:dom="manual" container, once the payment row has rendered
     */
    @api
    stripeMountPoints() {
        const found = {};
        this.template.querySelectorAll('.pf-surface__mount').forEach((node) => {
            found[node.dataset.stripe] = node;
        });
        return found;
    }

    /**
     * Where the owning page should mount PayPal Card Fields - the same contract stripeMountPoints
     * has, one node per data-paypal attribute (number/expiry/cvv) rather than data-stripe. A
     * separate method rather than a shared one keyed on gateway: the two never both have containers
     * on the page at once (isCardNumber/isExpiry only ever render one gateway's markup), but keeping
     * them apart means a caller can never accidentally ask this component for the wrong gateway's
     * nodes and get an empty object back with no signal why.
     *
     * @returns {Element|null} the lwc:dom="manual" containers, once the payment row has rendered
     */
    @api
    paypalMountPoints() {
        const found = {};
        this.template.querySelectorAll('.pf-surface__mount').forEach((node) => {
            if (node.dataset.paypal) {
                found[node.dataset.paypal] = node;
            }
        });
        return found;
    }

    /** What the payer typed into the two fields that are ours rather than Stripe's. */
    @api
    billingDetails() {
        return {
            name: (this.cardholderName || this.customerName || '').trim(),
            customer: (this.customerName || '').trim()
        };
    }

    /**
     * The routing number, account number and optional email the payer typed for ACH.
     *
     * Genuinely ours, unlike a card number - see the header comment above the cardnumber row for
     * why. The owning page reads this at commit time and hands it straight to
     * stripe.confirmUsBankAccountPayment; nothing here is validated beyond what the inputs
     * themselves accept, and nothing is ever sent to Apex.
     */
    @api
    bankDetails() {
        return {
            routingNumber: (this.routingNumber || '').trim(),
            accountNumber: (this.accountNumber || '').trim(),
            email: (this.achEmail || '').trim(),
            // Braintree's us-bank-account tokenizer only - blank for every other gateway.
            accountType: this.achAccountType,
            street: (this.achStreet || '').trim(),
            city: (this.achCity || '').trim(),
            state: (this.achState || '').trim(),
            zip: (this.achZip || '').trim(),
            mandateText: this.braintreeMandateText
        };
    }

    /**
     * The billing street address the payer typed for UPI.
     *
     * Stripe does not take a typed UPI ID - the payer pays by QR code or by being redirected to
     * their UPI app - but it does require billing_details.address.line1 for UPI. Same posture as
     * bankDetails() above: ours, read at commit time, handed straight to stripe.confirmUpiPayment,
     * never sent to Apex.
     */
    @api
    upiDetails() {
        return {
            address: (this.upiAddress || '').trim()
        };
    }

    /* ---------------------------------------------------------------------------------------
     * Ordering - the same resolution rule Apex uses
     * ------------------------------------------------------------------------------------- */

    /**
     * Resolves a stored order into a usable one.
     *
     * Forgiving in both directions, exactly as PayForceCheckoutDesign.resolveOrder is: an id this
     * build does not know is dropped, and any known id the stored order forgot is appended in its
     * shipped position. A row can never vanish from a checkout because of a stale stored value.
     */
    resolveOrder(stored, known) {
        const out = [];
        const seen = new Set();
        const legal = new Set(known);
        (Array.isArray(stored) ? stored : []).forEach((raw) => {
            const id = String(raw || '').trim().toLowerCase();
            if (legal.has(id) && !seen.has(id)) {
                out.push(id);
                seen.add(id);
            }
        });
        known.forEach((id) => {
            if (!seen.has(id)) {
                out.push(id);
            }
        });
        return out;
    }

    get sections() {
        const order = this.resolveOrder(this.design && this.design.sectionOrder, DEFAULT_SECTIONS);
        return order.map((id) => {
            /*
             * The card's section carries a modifier so the stylesheet can hand it the leftover
             * height - that is what lets a merchant's background image fill the page instead of
             * stopping where the card does. A :has() selector would say the same thing without the
             * class, but it is not worth depending on in the LWC style pipeline.
             */
            let wrapperClass = id === 'card'
                ? 'pf-surface__section pf-surface__section--card'
                : 'pf-surface__section';
            if (this.dragOverSection === id) {
                wrapperClass += ' pf-is-dragover';
            }
            return {
                id,
                isHeader: id === 'header',
                isCard: id === 'card',
                isFooter: id === 'footer',
                wrapperClass
            };
        });
    }

    /**
     * True once this merchant is actually on Authorize.Net. Drives the rows getter below, the
     * inline card fields, what Pay does and the disclaimer - the one place in this component gateway
     * names appear, since WHO OWNS WHAT still holds: this only decides what to render, never what to
     * send anywhere.
     */
    get isAuthorizeNet() {
        return this.gatewayName === 'Authorize.Net';
    }

    /**
     * True once this merchant is on PayPal. Drives the rows getter the same way isAuthorizeNet
     * does: the cardnumber/expiry rows mount PayPal's own Card Fields (NumberField, ExpiryField,
     * CVVField - see paypalMountPoints) instead of Stripe's, and the method chips row is skipped
     * entirely, since Card Fields collects one generic card with no Debit Card/ACH/Apple Pay split
     * for the payer to pick between.
     */
    get isPayPal() {
        return this.gatewayName === 'PayPal';
    }

    /**
     * True once this merchant is on Razorpay. Razorpay has no embedded fields: the payer pays in Razorpay's own
     * window, opened over this page when Pay securely is pressed. So the live checkout collects nothing here
     * beyond the payer's name - no chips, no card number, expiry or name-on-card rows - and shows a note in
     * their place. The design preview is not wired to a gateway and keeps every row, so a merchant arranging
     * the layout sees the same form whichever gateway is active.
     */
    get isRazorpay() {
        return this.gatewayName === 'Razorpay';
    }

    get showsRazorpayWindow() {
        return this.isRazorpay && !this.designMode;
    }

    /**
     * Set by the guest page. On it PayPal's SDK is told the page is about:// and its card fields never
     * answer, so they run in a frame instead (payforcePayPalFields); the Community page does not need it.
     */
    @api paypalInFrame = false;

    /** PayPal's card fields draw as one frame - for a guest, and not in the design preview. */
    get showsPayPalFrame() {
        return this.isPayPal && this.paypalInFrame === true && !this.designMode;
    }

    /**
     * The component hosting PayPal's card fields, for the page to start and submit. Null until the
     * payment row has rendered, or when this payer's PayPal fields are not in a frame.
     */
    @api
    payPalFrame() {
        return this.template.querySelector('c-payforce-pay-pal-fields');
    }

    /**
     * True once this merchant is on Braintree. Unlike Authorize.Net and PayPal it changes nothing about
     * the card rows - Hosted Fields mount into the same three boxes Stripe's Elements use - and only
     * adds what Braintree's ACH tokenizer insists on (account type and a billing address), plus the
     * mandate text it requires the payer to be shown.
     */
    get isBraintree() {
        return this.gatewayName === 'Braintree';
    }

    /** Which fields the Authorize.Net frame shows: the bank's when the ACH chip is picked, else the card's. */
    get authNetMode() {
        return this.isAchSelected ? 'bank' : 'card';
    }

    /**
     * The surface's own colours and type, in the shape the Authorize.Net card frame takes. That
     * frame is a separate document and cannot see the --pf-* properties set in surfaceStyle, so the
     * same validated design values travel to it by message instead.
     */
    get acceptJsTheme() {
        const t = this.theme;
        const d = this.design || {};
        return {
            ink: t.ink || '#F7F8F0',
            line: this.toRgba(t.accent || '#9CD5FF', 0.28),
            accent: t.accent || '#9CD5FF',
            muted: t.muted || '#7AAACE',
            font: t.font || 'system-ui, sans-serif',
            fontSize: `${d.fontSize || '14'}px`
        };
    }

    get rows() {
        const order = this.resolveOrder(this.design && this.design.rowOrder, DEFAULT_ROWS);
        return order.map((id) => ({
            id,
            isMerchant: id === 'merchant',
            isAmount: id === 'amount',
            isMeta: id === 'meta',
            isEmi: id === 'emi',
            isCustomer: id === 'customer' && !this.noMethodsAvailable,
            /*
             * The Credit Card / Debit Card / ACH / Apple Pay chips pick which Stripe instrument
             * mounts below - meaningless once the merchant is on PayPal, which collects nothing on
             * this page and has no such split. Left in place they show alongside the PayPal note
             * with nothing under them to actually change, so this row is skipped entirely on that
             * gateway. Still shown in designMode: the preview is not wired to a real gateway and a
             * merchant configuring the chip list needs to see it regardless of what is active today.
             */
            isMethods: id === 'methods' && !this.noMethodsAvailable && !this.showsRazorpayWindow && (this.designMode || !this.isPayPal || this.paypalInFrame === true),
            /*
             * Stripe's split mount points are suppressed for Authorize.Net, which has none. Its card
             * number, expiry and CVV are one inline block that takes the cardnumber row's place -
             * isAuthNetCard below - so the expiry row has nothing left to show. Not in designMode,
             * where nothing is collected. The same block serves a bank account when ACH is picked:
             * authNetMode tells it which fields to show.
             */
            /*
             * For a guest payer PayPal's three fields are likewise one frame in the cardnumber row's place
             * (isPayPalCard), leaving nothing for the expiry row. A Community payer keeps the plain boxes
             * PayPal's fields mount into, and so does the design preview, where nothing is collected.
             */
            isCardNumber: id === 'cardnumber' && !this.noMethodsAvailable && !this.isAuthorizeNet && !this.showsPayPalFrame && !this.showsRazorpayWindow,
            isRazorpayNote: id === 'cardnumber' && !this.noMethodsAvailable && this.showsRazorpayWindow,
            isAuthNetCard: id === 'cardnumber' && !this.noMethodsAvailable && this.isAuthorizeNet && !this.designMode,
            isPayPalCard: id === 'cardnumber' && !this.noMethodsAvailable && this.showsPayPalFrame,
            isExpiry: id === 'expiry' && !this.noMethodsAvailable && !this.isAuthorizeNet && !this.showsPayPalFrame && !this.showsRazorpayWindow,
            isName: id === 'name' && !this.noMethodsAvailable && !this.showsRazorpayWindow,
            isButton: id === 'button',
            isDisclaimer: id === 'disclaimer',
            wrapperClass: this.wrapperClassFor(id)
        }));
    }

    /**
     * The row's own class - the drag-over highlight every row can carry, plus, for the two rows
     * that hold an actual card number and its expiry/CVV (Stripe's split Elements or PayPal's Card
     * Fields, never Authorize.Net's own single-block card or either gateway's ACH fields), a marker
     * class that lets the stylesheet merge them into one bordered panel instead of two separately
     * boxed rows - see payforceCheckoutSurface.css's own rule on why it is CSS-adjacency-based
     * (.pf-surface__row--cardnumber + .pf-surface__row--expiry) rather than a DOM restructuring: a
     * merchant can drag "Name on Card" between these two rows in the Config Hub's design mode, and
     * when that happens the selector simply stops matching - two ordinary boxed rows, never a
     * half-merged one.
     */
    wrapperClassFor(id) {
        let cls = this.dragOverRow === id ? 'pf-surface__row pf-is-dragover' : 'pf-surface__row';
        const isCardFieldsRow =
            !this.isAuthorizeNet && !this.showsPayPalFrame && !this.isAchSelected && !this.isUpiSelected && !this.isApplePaySelected;
        if (id === 'cardnumber' && isCardFieldsRow) {
            cls += ' pf-surface__row--cardnumber';
        } else if (id === 'expiry' && isCardFieldsRow) {
            cls += ' pf-surface__row--expiry';
        }
        return cls;
    }

    /* ---------------------------------------------------------------------------------------
     * Styling, written from the design onto inline style
     *
     * Every value here was validated in PayForceCheckoutDesign before it travelled. It is written
     * into an inline style, which makes this the one CSS injection surface on a page served to
     * anonymous payers, so nothing reaches these getters unvalidated.
     * ------------------------------------------------------------------------------------- */

    get theme() {
        return (this.design && this.design.theme) || {};
    }

    get surfaceClass() {
        return this.designMode ? 'pf-surface pf-surface--design' : 'pf-surface';
    }

    get surfaceStyle() {
        const t = this.theme;
        const d = this.design || {};
        const parts = [
            `--pf-ground:${t.ground || '#F7F8F0'}`,
            `--pf-card:${t.card || '#355872'}`,
            `--pf-ink:${t.ink || '#F7F8F0'}`,
            `--pf-page-ink:${t.pageInk || t.ink || '#16171A'}`,
            `--pf-muted:${t.muted || '#7AAACE'}`,
            `--pf-accent:${t.accent || '#9CD5FF'}`,
            `--pf-btn:${t.accent || '#9CD5FF'}`,
            `--pf-btn-ink:${t.btnInk || t.card || '#355872'}`,
            `--pf-line:${this.toRgba(t.accent || '#9CD5FF', 0.28)}`,
            `--pf-glow:${this.toRgba(t.card || '#355872', 0.5)}`,
            `--pf-font:${t.font || 'system-ui, sans-serif'}`,
            `--pf-font-size:${d.fontSize || '14'}px`,
            `--pf-heading-weight:${d.headingWeight || '800'}`,
            `--pf-body-weight:${d.bodyWeight || '400'}`
        ];
        // Quoted, and only ever a validated http(s) URL - see PayForceCheckoutDesign.webUrlOrNull.
        parts.push(`--pf-bg-image:${d.backgroundImageUrl ? `url("${d.backgroundImageUrl}")` : 'none'}`);
        return parts.join(';');
    }

    /**
     * Minimal/Standard/Expanded controls how much room the header claims, not its colour - those
     * stay headerBackgroundColor/headerTextColor's job. Standard is the header's own default
     * padding and logo size (see payforceCheckoutSurface.css), so it is left off here rather than
     * repeated, and only the other two override it.
     */
    get navigationDensityStyle() {
        const nav = String((this.design && this.design.navigationAppearance) || 'Standard');
        if (nav === 'Minimal') {
            return 'padding:0.5rem 1rem;--pf-header-logo-max:1.8rem';
        }
        if (nav === 'Expanded') {
            return 'padding:1.3rem 1.4rem;--pf-header-logo-max:3rem';
        }
        return '';
    }

    get headerStyle() {
        const d = this.design || {};
        return [
            `background:${d.headerBackgroundColor || 'transparent'}`,
            `color:${d.headerTextColor || 'inherit'}`,
            `justify-content:${this.justify(d.logoPlacement)}`,
            this.navigationDensityStyle
        ].join(';');
    }

    get footerStyle() {
        const d = this.design || {};
        return [
            `background:${d.footerBackgroundColor || 'transparent'}`,
            `color:${d.footerTextColor || 'inherit'}`,
            `align-items:${this.justify(d.footerAlignment)}`
        ].join(';');
    }

    get cardStyle() {
        return '';
    }

    justify(alignment) {
        const value = String(alignment || 'Center').toLowerCase();
        if (value === 'left') {
            return 'flex-start';
        }
        return value === 'right' ? 'flex-end' : 'center';
    }

    /**
     * Expands a hex literal into rgba(). --pf-line and --pf-glow are the two translucent properties,
     * and CSS has no portable way to apply an alpha to an inherited hex custom property.
     */
    toRgba(hex, alpha) {
        if (typeof hex !== 'string' || !/^#(?:[0-9a-f]{3}|[0-9a-f]{6})$/i.test(hex.trim())) {
            return hex;
        }
        const digits = hex.trim().slice(1);
        const full = digits.length === 3 ? digits.split('').map((c) => c + c).join('') : digits;
        const red = parseInt(full.slice(0, 2), 16);
        const green = parseInt(full.slice(2, 4), 16);
        const blue = parseInt(full.slice(4, 6), 16);
        return `rgba(${red}, ${green}, ${blue}, ${alpha})`;
    }

    /* ---------------------------------------------------------------------------------------
     * Chrome
     * ------------------------------------------------------------------------------------- */

    get showHeader() {
        return Boolean(this.design && this.design.showHeader);
    }
    get showFooter() {
        return Boolean(this.design && this.design.showFooter);
    }
    get hasLogo() {
        return Boolean(this.design && this.design.logoUrl);
    }
    /** The card's own logo row only draws one when there is no header already showing it. */
    get hasCardLogo() {
        return this.hasLogo && !this.showHeader;
    }
    get showFooterLogo() {
        return Boolean(this.design && this.design.showLogoInFooter && this.design.logoUrl);
    }
    get hasHeaderText() {
        return Boolean(this.design && this.design.headerText);
    }
    get hasFooterText() {
        return Boolean(this.design && this.design.footerText);
    }
    get hasCopyright() {
        return Boolean(this.design && this.design.copyrightText);
    }
    get hasSocialLinks() {
        return Boolean(this.design && this.design.socialLinks);
    }

    /* ---------------------------------------------------------------------------------------
     * The payment being shown
     * ------------------------------------------------------------------------------------- */

    get resolvedMerchantName() {
        return this.designMode ? SAMPLE.merchantName : this.merchantName;
    }
    get resolvedAmount() {
        return this.designMode ? SAMPLE.amount : this.amount;
    }
    get resolvedCurrency() {
        return (this.designMode ? SAMPLE.currencyCode : this.currencyCode) || 'USD';
    }
    get resolvedInvoiceReference() {
        return this.designMode ? SAMPLE.invoiceReference : this.invoiceReference;
    }

    get formattedAmount() {
        return this.formatMoney(this.resolvedAmount);
    }

    get hasInvoiceReference() {
        return Boolean(this.resolvedInvoiceReference);
    }
    get hasDueDate() {
        return Boolean(this.formattedDueDate);
    }
    get hasMeta() {
        return this.hasInvoiceReference || this.hasDueDate;
    }

    /**
     * The pay-by line: the date, the time and the payer's own time zone, e.g. "Oct 8, 2026, 10:00 AM (IST)".
     * dueDate alone is only the date part of the link's expiry (in GMT), so it cannot say whether to pay by
     * morning or midnight; expiresOn is the actual moment, and is shown in the time zone the payer is in.
     * A link with no expiry has neither, and falls through to the date alone.
     */
    get formattedDueDate() {
        try {
            let date;
            if (this.designMode) {
                date = new Date();
                date.setDate(date.getDate() + SAMPLE.dueDays);
                date.setHours(17, 0, 0, 0);
                return this.formatPayBy(date);
            }
            if (this.expiresOn) {
                const expires = new Date(this.expiresOn);
                if (!Number.isNaN(expires.getTime())) {
                    return this.formatPayBy(expires);
                }
            }
            if (!this.dueDate) {
                return '';
            }
            // A Date from Apex arrives as YYYY-MM-DD; parsed as UTC it would slip a day westward.
            const [year, month, day] = String(this.dueDate).split('-').map(Number);
            date = new Date(year, (month || 1) - 1, day || 1);
            return new Intl.DateTimeFormat(undefined, {
                year: 'numeric',
                month: 'short',
                day: 'numeric'
            }).format(date);
        } catch (e) {
            return this.designMode ? '' : String(this.dueDate);
        }
    }

    formatPayBy(date) {
        const text = new Intl.DateTimeFormat(undefined, {
            year: 'numeric',
            month: 'short',
            day: 'numeric',
            hour: 'numeric',
            minute: '2-digit'
        }).format(date);
        return `${text} (${this.timeZoneLabel(date)})`;
    }

    /** "IST", "PDT" and so on. The short name a browser gives India is "GMT+5:30", which nobody there writes. */
    timeZoneLabel(date) {
        const zone = new Intl.DateTimeFormat().resolvedOptions().timeZone;
        if (zone === 'Asia/Kolkata' || zone === 'Asia/Calcutta') {
            return 'IST';
        }
        const parts = new Intl.DateTimeFormat('en-US', { timeZoneName: 'short' }).formatToParts(date);
        const named = parts.find((part) => part.type === 'timeZoneName');
        return named ? named.value : zone;
    }

    formatMoney(value) {
        if (value === null || value === undefined || value === '') {
            return '';
        }
        try {
            return new Intl.NumberFormat(undefined, {
                style: 'currency',
                currency: this.resolvedCurrency,
                maximumFractionDigits: 2
            }).format(Number(value));
        } catch (e) {
            // An unknown currency code should cost the payer the symbol, not the figure.
            return `${this.resolvedCurrency} ${Number(value).toFixed(2)}`.trim();
        }
    }

    get payLabel() {
        return `Pay ${this.formattedAmount}`;
    }

    /* ---------------------------------------------------------------------------------------
     * Method chips
     * ------------------------------------------------------------------------------------- */

    get resolvedMethods() {
        const list = this.designMode ? SAMPLE.methods : this.methods;
        const methods = Array.isArray(list) ? list : [];
        /*
         * A guest on PayPal pays by card in PayPal's own fields, so only the card chips mean anything
         * there: PayPal Wallet and Pay in 4 leave this page for PayPal, and PayPal has no bank debit
         * here. Both card chips show the same fields.
         */
        return this.showsPayPalFrame ? methods.filter((label) => PAYPAL_CARD_METHODS.has(label)) : methods;
    }

    /**
     * Which method the payer has picked. Defaults to the merchant's first, so the card fields below
     * are usable the moment the page loads rather than after a click nobody knows to make.
     */
    pickedMethod = null;

    get selectedMethod() {
        return this.pickedMethod || this.resolvedMethods[0] || null;
    }

    /**
     * The same value as selectedMethod, read from outside.
     *
     * pfmethod only fires on a click, so a page that needs to know what is selected on the very
     * first render - before the payer has ever clicked a chip, when the default is simply the
     * merchant's first enabled method - has nothing to read it from otherwise. Needed once ACH
     * existed: which Stripe instrument the page mounts has to match what this component is already
     * showing, including when ACH is that first, un-clicked default.
     */
    @api
    get currentMethod() {
        return this.selectedMethod;
    }

    get methodChips() {
        const picked = this.selectedMethod;
        return this.resolvedMethods.map((label, index) => {
            const on = label === picked;
            return {
                key: `pm-${index}-${label}`,
                label,
                selected: on,
                css: on ? 'pf-surface__method pf-is-on' : 'pf-surface__method'
            };
        });
    }

    /**
     * The payer picked a method.
     *
     * Reported upward as well as held here: only the owning page knows whether the method it names
     * can actually be collected by the card fields below, and it is the page that has to say so.
     */
    handleMethodPick(event) {
        this.pickedMethod = event.currentTarget.dataset.method;
        this.dispatchEvent(new CustomEvent('pfmethod', { detail: { method: this.pickedMethod } }));
    }

    get hasMethodChips() {
        return this.methodChips.length > 0;
    }

    /**
     * Whether the payer has picked the ACH chip, which swaps what the cardnumber and expiry rows
     * render: one bank-account mount instead of the card number, and nothing at all instead of
     * expiry/CVV, which a bank account has no equivalent of. The row ids and their order are
     * unchanged either way - see stripeMountPoints - so nothing about designMode's drag-and-drop
     * ordering has to know this exists.
     */
    get isAchSelected() {
        return this.selectedMethod === 'ACH';
    }

    /**
     * Whether the payer has picked the UPI chip, same swapping role as isAchSelected above: the
     * cardnumber row becomes a single VPA field, the expiry row becomes a short explanatory note
     * instead of MM/YY and CVV, which UPI has no equivalent of.
     */
    get isUpiSelected() {
        return this.selectedMethod === 'UPI';
    }

    /**
     * Whether the payer has picked the Apple Pay chip, same swapping role as isUpiSelected above:
     * the cardnumber row becomes Stripe's own Payment Request Button (mounted exactly like the
     * cardNumber Element - see stripeMountPoints, which already picks up any data-stripe node), the
     * expiry row becomes a short explanatory note, which Apple Pay has no card-field equivalent of.
     */
    get isApplePaySelected() {
        return this.selectedMethod === 'Apple Pay';
    }

    /**
     * True when the merchant has switched EVERY payment method off in Config Hub, so there is nothing the payer
     * could pay with. Read off the raw list the page was given, not resolvedMethods: that one is narrowed further
     * for a guest on PayPal, and a merchant who has methods on has not run out of them. An absent list (the page
     * is still loading, or a caller that passes none) is not an empty one, and is never read as 'none'.
     *
     * Not in designMode: the Config Hub preview keeps its own 'No payment methods enabled yet.' row, because there
     * the merchant is arranging a layout and is the person who can switch a method back on.
     */
    get noMethodsAvailable() {
        return !this.designMode && Array.isArray(this.methods) && this.methods.length === 0;
    }

    get noMethodsMessage() {
        return NO_METHODS_MESSAGE;
    }

    /** Only the Config Hub says so out loud: on a real checkout an empty row is simply absent. */
    get hasNoMethods() {
        return this.designMode && this.methodChips.length === 0;
    }

    /* ---------------------------------------------------------------------------------------
     * The card fields
     * ------------------------------------------------------------------------------------- */

    get hasInstrumentError() {
        return Boolean(this.instrumentError);
    }

    get nameFieldLabel() {
        if (this.isAchSelected) {
            return 'Account Holder Name';
        }
        return this.isUpiSelected ? 'Name' : 'Name on Card';
    }

    get nameFieldPlaceholder() {
        if (this.isAchSelected) {
            return 'Name on the bank account';
        }
        return this.isUpiSelected ? 'Your name' : 'Name on card';
    }

    get disclaimerText() {
        if (this.designMode) {
            return DISCLAIMER_DESIGN;
        }
        if (this.isRazorpay) {
            return DISCLAIMER_RAZORPAY;
        }
        if (this.isPayPal) {
            return DISCLAIMER_PAYPAL;
        }
        if (this.isAuthorizeNet) {
            return this.isAchSelected ? DISCLAIMER_AUTHORIZE_NET_BANK : DISCLAIMER_AUTHORIZE_NET;
        }
        return DISCLAIMER_LIVE;
    }

    /**
     * The button's face once paid. A card is "Held" (authorised, then captured); a bank debit is
     * "Submitted"; PayPal captures the moment it approves, so "Paid" is the honest word for it.
     */
    get doneLabel() {
        if (this.isPayPal || this.isRazorpay) {
            return 'Paid';
        }
        return this.isAuthorizeNet && this.isAchSelected ? 'Submitted' : 'Held';
    }

    /**
     * What the authorised block says. A bank debit is not "authorised and held": it has been
     * submitted and will clear in a few business days, so the page says that rather than the card
     * wording the parents pass down (or the default) - which would be untrue of it. PayPal is
     * simpler still: the money really has moved by the time this shows.
     */
    get confirmationText() {
        if (this.isAuthorizeNet && this.isAchSelected) {
            return CONFIRMATION_AUTHORIZE_NET_BANK;
        }
        if (this.isPayPal) {
            return 'Your PayPal payment is complete.';
        }
        if (this.isRazorpay) {
            return 'Your payment is complete.';
        }
        return this.confirmationMessage;
    }

    get hasError() {
        return Boolean(this.errorMessage);
    }

    /* ---------------------------------------------------------------------------------------
     * The two fields that are ours
     *
     * A person's name is not card data, so these are ordinary inputs rather than Stripe iframes.
     * They are held here and read back by the owning page at confirm time - see billingDetails.
     * ------------------------------------------------------------------------------------- */

    customerName = '';
    cardholderName = '';

    /** ACH's own fields - ours, not Stripe's. See bankDetails() and the cardnumber row's header. */
    routingNumber = '';
    accountNumber = '';
    achEmail = '';

    /** UPI's own field - ours, not Stripe's. See upiDetails() and the cardnumber row's header. */
    upiAddress = '';

    /**
     * The QR code and pay link Stripe returned for a UPI payment in flight, or undefined. Stripe.js
     * cannot draw its own QR modal under Lightning Web Security (it inserts into document.body), so
     * the owning page hands the details here and this draws them. { imageUrl, payUrl }
     */
    @api upiQr;

    handleCustomerInput(event) {
        this.customerName = event.target.value;
    }

    handleCardholderInput(event) {
        this.cardholderName = event.target.value;
    }

    /*
     * Routing and account number are ours to validate - unlike the card fields, these are plain
     * inputs on our own page, not a gateway's iframe checking anything for us. Filtered to digits
     * as they are typed, not just complained about after: a payer who tries to paste in letters or
     * an obviously-too-long string should find they simply cannot, rather than discover it only at
     * Pay. ABA routing numbers are always exactly nine digits; account numbers have no single fixed
     * length across US banks, so the cap here (20) is generous rather than exact.
     */
    handleRoutingNumberInput(event) {
        const digits = (event.target.value || '').replace(/\D/g, '').slice(0, 9);
        this.routingNumber = digits;
        event.target.value = digits;
    }

    handleAccountNumberInput(event) {
        const digits = (event.target.value || '').replace(/\D/g, '').slice(0, 20);
        this.accountNumber = digits;
        event.target.value = digits;
    }

    /** Empty is not wrong yet - that is what the "enter both" message under Pay already covers. */
    get routingNumberError() {
        if (!this.routingNumber) {
            return '';
        }
        return /^\d{9}$/.test(this.routingNumber) ? '' : 'Routing number must be exactly 9 digits.';
    }

    get accountNumberError() {
        if (!this.accountNumber) {
            return '';
        }
        return /^\d{4,20}$/.test(this.accountNumber) ? '' : 'Account number must be 4 to 20 digits.';
    }

    get achFieldError() {
        return this.isAchSelected ? (this.routingNumberError || this.accountNumberError) : '';
    }

    get hasAchFieldError() {
        return Boolean(this.achFieldError);
    }

    handleAchEmailInput(event) {
        this.achEmail = event.target.value;
    }

    /* Braintree ACH only: what its tokenizer requires beyond the routing and account numbers. */
    achAccountType = 'checking';
    achStreet = '';
    achCity = '';
    achState = '';
    achZip = '';

    get isAchChecking() {
        return this.achAccountType === 'checking';
    }

    get isAchSavings() {
        return this.achAccountType === 'savings';
    }

    handleAchAccountTypeInput(event) {
        this.achAccountType = event.target.value === 'savings' ? 'savings' : 'checking';
    }

    handleAchStreetInput(event) {
        this.achStreet = event.target.value;
    }

    handleAchCityInput(event) {
        this.achCity = event.target.value;
    }

    handleAchStateInput(event) {
        const letters = (event.target.value || '').replace(/[^A-Za-z]/g, '').slice(0, 2).toUpperCase();
        this.achState = letters;
        event.target.value = letters;
    }

    handleAchZipInput(event) {
        const digits = (event.target.value || '').replace(/\D/g, '').slice(0, 5);
        this.achZip = digits;
        event.target.value = digits;
    }

    /** Empty is not wrong yet - the commit step asks for anything still missing. */
    get braintreeAddressError() {
        if (!this.isBraintree) {
            return '';
        }
        if (this.achState && this.achState.length !== 2) {
            return 'Enter the 2-letter state, for example CA.';
        }
        if (this.achZip && this.achZip.length !== 5) {
            return 'Enter a 5-digit ZIP code.';
        }
        return '';
    }

    get hasBraintreeAddressError() {
        return Boolean(this.braintreeAddressError);
    }

    /**
     * The authorisation Braintree requires the payer to be shown before a bank debit - the single-entry
     * wording from Braintree's ACH guide. It is shown under the fields and the exact same string is what
     * tokenize() is given, so what the payer read is what they authorised.
     */
    get braintreeMandateText() {
        const business = this.merchantName || 'the merchant';
        return 'By clicking "Pay securely", I authorize Braintree, a service of PayPal, on behalf of ' + business +
            ' (i) to verify my bank account information using bank information and consumer reports and (ii) to debit my bank account.';
    }

    /** Optional, like routingNumberError/accountNumberError - empty is not wrong yet. */
    get achEmailError() {
        if (!this.achEmail.trim()) {
            return '';
        }
        return /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(this.achEmail.trim())
            ? ''
            : 'Enter a valid email address.';
    }

    get hasAchEmailError() {
        return Boolean(this.achEmailError);
    }

    handleUpiAddressInput(event) {
        this.upiAddress = event.target.value;
    }

    /** Empty is not wrong yet - same posture as routingNumberError above. */
    get upiAddressError() {
        const value = this.upiAddress.trim();
        if (!value) {
            return '';
        }
        return value.length >= 3 ? '' : 'Enter your street address.';
    }

    get hasUpiFieldError() {
        return this.isUpiSelected && Boolean(this.upiAddressError);
    }

    /** Nothing is typeable once the payment is in flight or done. */
    get inputsDisabled() {
        return this.busy || this.authorized;
    }

    /**
     * Whether there is anything to pay WITH.
     *
     * Set by the owning page once Stripe's three card fields have actually mounted. Until then the
     * boxes are empty outlines and pressing Pay can only produce an error, so the button says so by
     * being unpressable rather than by letting a payer find out. In designMode there is nothing to
     * mount and the drawing of the button is never pressable anyway.
     */
    @api cardReady = false;

    /*
     * hasInstrumentError added deliberately: without it, a payer could press Pay while Stripe's own
     * live field validation was already showing "Your card's expiration year is in the past." right
     * above the button, and the submit would fail a second later with the identical message from
     * Stripe repeated again under the button - the same sentence twice, in two different spots, for
     * one problem. Disabling on it here means that second failure - and its duplicate message -
     * never has the chance to happen: the button simply will not press while the fields are
     * invalid.
     */
    get payDisabled() {
        // Nothing to pay with, so nothing to press - and the reason is shown beside the button (noMethodsMessage).
        return this.noMethodsAvailable || this.busy || this.authorized || !this.cardReady || this.tokenizing
            || this.hasInstrumentError || this.hasAchFieldError
            || (this.isAchSelected && this.hasAchEmailError)
            || (this.isAchSelected && this.hasBraintreeAddressError);
    }

    /** True while the Authorize.Net card is being turned into a token - the press is already spent. */
    tokenizing = false;

    /* ---------------------------------------------------------------------------------------
     * The instalment plan
     * ------------------------------------------------------------------------------------- */

    get hasEmiPlan() {
        return Number(this.emiMonths) > 0;
    }

    get emiHeading() {
        return this.hasEmiPlan ? `${this.emiMonths} monthly instalments` : '';
    }

    get emiBadge() {
        if (!this.hasEmiPlan) {
            return '';
        }
        return this.emiNoCost ? 'No-Cost EMI' : `${this.trimRate(this.emiInterestRate)}% a year`;
    }

    trimRate(rate) {
        const value = Number(rate);
        return Number.isFinite(value) ? String(Number(value.toFixed(2))) : '0';
    }

    get emiRows() {
        if (!this.hasEmiPlan) {
            return [];
        }
        const rows = [];
        if (Number(this.emiMonths) > 1) {
            rows.push({
                key: 'monthly',
                label: `Monthly instalment × ${Number(this.emiMonths) - 1}`,
                value: this.formatMoney(this.emiMonthlyAmount),
                css: 'pf-surface__emi-row'
            });
        }
        rows.push({ key: 'final', label: 'Final instalment', value: this.formatMoney(this.emiFinalAmount), css: 'pf-surface__emi-row' });
        rows.push({ key: 'principal', label: 'Amount', value: this.formatMoney(this.emiPrincipal), css: 'pf-surface__emi-row' });
        rows.push({
            key: 'interest',
            label: 'Interest',
            value: this.emiNoCost ? 'None' : this.formatMoney(this.emiTotalInterest),
            css: 'pf-surface__emi-row'
        });
        rows.push({ key: 'total', label: 'Total payable', value: this.formatMoney(this.emiTotalPayable), css: 'pf-surface__emi-row pf-is-total' });
        return rows;
    }

    get unpaidInstalments() {
        const list = Array.isArray(this.emiInstalments) ? this.emiInstalments : [];
        return list.filter((i) => i.paid !== true);
    }

    get selection() {
        return Array.isArray(this.selectedInstalments) ? this.selectedInstalments : [];
    }

    get instalmentRows() {
        if (!this.hasEmiPlan) {
            return [];
        }
        const list = Array.isArray(this.emiInstalments) ? this.emiInstalments : [];
        return list.map((i) => {
            const paid = i.paid === true;
            const selected = !paid && this.selection.includes(i.instalmentNumber);
            return {
                key: `emi-${i.instalmentNumber}`,
                number: i.instalmentNumber,
                label: `Instalment ${i.instalmentNumber} of ${this.emiMonths}`,
                amount: this.formatMoney(i.amount),
                paid,
                selected,
                disabled: paid || this.busy,
                status: paid ? 'Paid' : '',
                css: paid
                    ? 'pf-surface__emi-pick pf-is-paid'
                    : (selected ? 'pf-surface__emi-pick pf-is-selected' : 'pf-surface__emi-pick')
            };
        });
    }

    get hasUnpaidInstalments() {
        return this.unpaidInstalments.length > 0;
    }

    get allInstalmentsSelected() {
        const unpaid = this.unpaidInstalments;
        return unpaid.length > 0 && unpaid.every((i) => this.selection.includes(i.instalmentNumber));
    }

    get selectAllDisabled() {
        return this.busy || !this.hasUnpaidInstalments;
    }

    get selectAllLabel() {
        return this.allInstalmentsSelected ? 'Clear all' : 'Select all';
    }

    get selectedInstalmentTotal() {
        return this.unpaidInstalments
            .filter((i) => this.selection.includes(i.instalmentNumber))
            .reduce((sum, i) => sum + Number(i.amount), 0);
    }

    get selectedSummary() {
        if (!this.hasUnpaidInstalments) {
            return 'Every instalment on this plan is paid.';
        }
        const count = this.selection.length;
        if (count === 0) {
            return 'Tick the instalments you want to pay now.';
        }
        return `Paying ${count} instalment${count > 1 ? 's' : ''}: ${this.formatMoney(this.selectedInstalmentTotal)}.`;
    }

    /**
     * True only when paying the ticked instalments now would still leave at least one more owed -
     * ticking "automatically pay the rest" on the very last instalment would have nothing left to
     * automate, so the option is not offered at all rather than offered and silently doing nothing.
     */
    get showAutoPayOption() {
        return this.autoPayAvailable && this.hasEmiPlan && this.unpaidInstalments.length > this.selection.length;
    }

    handleToggleAutoPay(event) {
        this.dispatchEvent(new CustomEvent('pfautopay', { detail: { checked: event.target.checked } }));
    }

    /*
     * Instalment choices leave as an event rather than being applied here. The owning page decides
     * what is paid, because it is the one that will send the amount to a gateway.
     */
    handleToggleInstalment(event) {
        const number = Number(event.currentTarget.dataset.number);
        const already = this.selection.includes(number);
        const next = already ? this.selection.filter((n) => n !== number) : [...this.selection, number];
        this.dispatchEvent(new CustomEvent('pfinstalments', { detail: { selected: next } }));
    }

    handleToggleAllInstalments() {
        const next = this.allInstalmentsSelected ? [] : this.unpaidInstalments.map((i) => i.instalmentNumber);
        this.dispatchEvent(new CustomEvent('pfinstalments', { detail: { selected: next } }));
    }

    /**
     * The payer clicked "Pay securely". For Stripe this has always meant "the fields are already
     * mounted and ready - go confirm now", so pfcommit fires immediately, unchanged.
     *
     * Authorize.Net has to turn the card into a token first, and that is asynchronous. So this one
     * press asks the inline card fields to validate and tokenise; pfcommit follows from
     * handleAcceptToken / handleAcceptError below, once there is genuinely something to commit. The
     * payer presses once - there is no second form.
     */
    handleCommit() {
        if (this.isAuthorizeNet) {
            if (this.tokenizing) {
                return;
            }
            const fields = this.template.querySelector('c-payforce-authorize-net-button');
            if (!fields) {
                this.dispatchEvent(new CustomEvent('pfcommit', {
                    detail: { error: 'Could not load the payment form. Please refresh and try again.' }
                }));
                return;
            }
            this.tokenizing = true;
            /*
             * The holder's name is this page's own field, already labelled "Account Holder Name" for
             * ACH, so the frame is handed it rather than asking for it twice. A card ignores it.
             */
            Promise.resolve(fields.tokenize({ name: this.billingDetails().name })).finally(() => {
                this.tokenizing = false;
            });
            return;
        }
        this.dispatchEvent(new CustomEvent('pfcommit'));
    }

    /**
     * The card fields produced a token. This is the Authorize.Net equivalent of "the payer is ready
     * to commit" - the same event Stripe's flow fires on the button click itself, just later,
     * because tokenising happened asynchronously in between. Carrying the token on pfcommit's
     * detail keeps one event name instead of teaching the owning page a second one to listen for.
     */
    handleAcceptToken(event) {
        const token = event && event.detail && event.detail.token;
        if (!token) {
            return;
        }
        // bank is set only for a bank debit ({bankName}); its presence is how the owning page knows to
        // call the bank Apex method instead of the card one. A card's detail is still just {token}.
        const bank = event.detail.bank;
        this.dispatchEvent(new CustomEvent('pfcommit', { detail: bank ? { token, bank } : { token } }));
    }

    /**
     * The card fields could not produce a token - an incomplete or invalid field, a card Authorize.Net
     * refused, a form that did not load. Reported the same way a Stripe decline is: through pfcommit,
     * with the error instead of a token, so the owning page has exactly one place that decides what
     * a failed pfcommit means.
     */
    handleAcceptError(event) {
        const message = (event && event.detail && event.detail.message) || null;
        this.dispatchEvent(new CustomEvent('pfcommit', { detail: { error: message } }));
    }

    /**
     * Drives the pay button's face from the state the owning page reports.
     *
     * THE PAGE MUST NOT DO THIS ITSELF. It used to: it reached through this component's shadowRoot
     * to call startLoading() on the button directly. Lightning Web Security does not allow a parent
     * to read a child's shadowRoot, so that threw a TypeError before the payment could start - and
     * because it threw ahead of the try block, the press produced no error, no spinner and no
     * charge. The button simply did nothing, which is the worst way for a payment page to fail.
     *
     * The button lives in this template, so only this component can address it. The page owns the
     * state; this owns the face.
     */
    renderedCallback() {
        const button = this.template.querySelector('c-payforce-capture-button');
        if (!button) {
            return;
        }
        if (this.authorized) {
            button.markDone();
        } else if (this.busy) {
            button.startLoading();
        } else {
            button.reset();
        }
    }

    /* ---------------------------------------------------------------------------------------
     * designMode: rearranging the page
     *
     * The order is reported upward as pforder and persisted by the Config Hub, which is what makes
     * the arrangement reach a real checkout. An earlier build kept it in component state only, so
     * dragging looked like it worked and changed nothing a payer would ever see.
     * ------------------------------------------------------------------------------------- */

    dragOverSection = null;
    dragOverRow = null;
    _draggedSection = null;
    _draggedRow = null;

    handleSectionDragStart(event) {
        this._draggedSection = event.currentTarget.dataset.id;
    }
    handleSectionDragOver(event) {
        if (this._draggedSection) {
            event.preventDefault();
            this.dragOverSection = event.currentTarget.dataset.id;
        }
    }
    handleSectionDrop(event) {
        event.preventDefault();
        const target = event.currentTarget.dataset.id;
        const next = this.reorder(this.sections.map((s) => s.id), this._draggedSection, target);
        this.clearDrag();
        this.dispatchEvent(new CustomEvent('pforder', { detail: { sectionOrder: next } }));
    }

    handleRowDragStart(event) {
        this._draggedRow = event.currentTarget.dataset.id;
        // Stop the row's drag from also being read as the card section being dragged.
        event.stopPropagation();
    }
    handleRowDragOver(event) {
        if (this._draggedRow) {
            event.preventDefault();
            event.stopPropagation();
            this.dragOverRow = event.currentTarget.dataset.id;
        }
    }
    handleRowDrop(event) {
        event.preventDefault();
        event.stopPropagation();
        const target = event.currentTarget.dataset.id;
        const next = this.reorder(this.rows.map((r) => r.id), this._draggedRow, target);
        this.clearDrag();
        this.dispatchEvent(new CustomEvent('pforder', { detail: { rowOrder: next } }));
    }

    handleDragEnd() {
        this.clearDrag();
    }

    clearDrag() {
        this._draggedSection = null;
        this._draggedRow = null;
        this.dragOverSection = null;
        this.dragOverRow = null;
    }

    /** Moves dragged to sit where target is, leaving everything else in its relative order. */
    reorder(ids, dragged, target) {
        if (!dragged || !target || dragged === target) {
            return ids;
        }
        const out = ids.filter((id) => id !== dragged);
        const at = out.indexOf(target);
        if (at < 0) {
            return ids;
        }
        out.splice(at, 0, dragged);
        return out;
    }
}