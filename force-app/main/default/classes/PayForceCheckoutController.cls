/**
 * PayForceCheckoutController
 * --------------------------
 * The single Apex entry point for the guest checkout experience. The payforceCheckout LWC calls
 * getCheckoutContext to render the panel, and authorizePayment to place the hold.
 *
 * WHY `without sharing`
 *   Guest users on an Experience Cloud site cannot reach Payment_Link__c through sharing, so access
 *   is gated by the opaque link token instead of by record sharing.
 *
 *   The token IS the credential. Every query in this class is anchored on it, and no method accepts
 *   a record Id from the client, so a caller that cannot present a live, unexpired, unused token
 *   learns nothing about any merchant, request or payment.
 *
 * SECURITY POSTURE
 *   - No card number, expiry, CVV/CVC or gateway secret is accepted, stored, logged or transmitted
 *     by this class. The only instrument identifier that moves is the opaque paymentMethodToken
 *     minted by the gateway's own hosted fields; it is never written to a field, never placed in an
 *     Audit_Log__c row and never sent to the debug log.
 *   - Theme colours are re-validated against a strict hex pattern before they leave this class. The
 *     LWC writes them straight into inline `style`, so an unvalidated Site_Configuration__c value
 *     would be a CSS injection vector. Anything that is not a #rgb or #rrggbb literal is discarded
 *     and the Inverted default is used instead.
 *   - An invalid link returns the reason and nothing else - no merchant name, no amount, no invoice
 *     reference. Only the non-sensitive theme travels, so the rejection page stays on brand.
 *   - getCheckoutContext never throws. Every rejection is reported through invalidReason, and an
 *     unexpected failure degrades to the generic "not valid" message rather than surfacing a stack.
 *
 * BULK POSTURE
 *   getCheckoutContext issues at most two SOQL queries and zero DML - it is cacheable, so DML is not
 *   even legal here. authorizePayment issues its queries, then one callout, then a fixed number of
 *   DML statements, in that order, because DML before a callout would leave uncommitted work pending.
 *   Nothing in this class queries, updates or calls out from inside a loop.
 *
 * Field API names were read from objects/Payment_Link__c/fields/, objects/Payment_Request__c/fields/,
 * objects/Payment__c/fields/ and objects/Site_Configuration__c/fields/. Nothing here is guessed.
 */
public without sharing class PayForceCheckoutController {
    // ------------------------------------------------------------------ contract type

    /** Everything the checkout page needs to render, in one round trip. */
    public class CheckoutContext {
        @AuraEnabled
        public Boolean valid;
        @AuraEnabled
        public String invalidReason;
        @AuraEnabled
        public String merchantName;
        @AuraEnabled
        public Decimal amount;
        @AuraEnabled
        public String currencyCode;
        @AuraEnabled
        public String invoiceReference;
        /*
         * The record the link was raised from. Reported so the page can check it against the id in
         * the URL; it is never used to find the payment, which is what the token is for.
         */
        @AuraEnabled
        public String relatedRecordId;

        /*
         * True when this link was raised for a Community payer and the person holding it has not
         * signed in. The checkout component reads it and sends them to the site's login page.
         *
         * A Guest link never sets it, whoever opens it - that is the whole difference between the
         * two audiences, and it is decided here rather than from anything in the URL, which the
         * payer controls.
         */
        @AuraEnabled
        public Boolean requiresLogin = false;

        /*
         * Where to send them to sign in. Read from the merchant's active Site_Configuration__c, so
         * moving the Experience site is a Config Hub edit and not a code change.
         */
        @AuraEnabled
        public String experienceSiteUrl;
        @AuraEnabled
        public Date dueDate;
        /** The moment the link stops working - the real pay-by time. dueDate is only its date, in GMT. */
        @AuraEnabled
        public Datetime expiresOn;

        /*
         * The instalment plan this payment was quoted as, when it was quoted as one.
         *
         * emiMonths is the flag as well as a figure: null means an ordinary link and the checkout
         * shows no breakdown at all, which is every link raised before EMI existed and every one
         * raised by generateLink since. Nothing here is recalculated - these are the figures stored
         * on the Payment_Request__c when the link was raised, so the payer sees what was quoted to
         * them and not what today's rate would produce.
         *
         * amount is the total payable for an EMI link - the link is raised for it, and it is what
         * the payer is charged, in one payment. emiPrincipal is what was asked for before interest.
         * See PayForceLinkService.generateEmiLink.
         */
        @AuraEnabled
        public Integer emiMonths;
        /** What was asked for before interest. Equals amount for a No-Cost EMI. */
        @AuraEnabled
        public Decimal emiPrincipal;
        @AuraEnabled
        public Decimal emiMonthlyAmount;
        @AuraEnabled
        public Decimal emiFinalAmount;
        @AuraEnabled
        public Decimal emiTotalPayable;
        @AuraEnabled
        public Decimal emiTotalInterest;
        @AuraEnabled
        public Decimal emiInterestRate;
        @AuraEnabled
        public Boolean emiNoCost = false;

        /**
         * The instalments, one row per month, each carrying whether it is already settled.
         *
         * The payer ticks the ones they want to pay now, so the checkout needs them individually
         * rather than as a monthly figure and a count. Rebuilt from the two stored figures by
         * PayForceEmiCalculator.schedule - see its header on why that cannot drift from the quote.
         */
        @AuraEnabled
        public List<PayForceEmiCalculator.Instalment> emiInstalments =
            new List<PayForceEmiCalculator.Instalment>();

        /** What is still owed across every unpaid instalment. */
        @AuraEnabled
        public Decimal emiAmountDue;

        @AuraEnabled
        public String captureType;
        @AuraEnabled
        public String layout;
        @AuraEnabled
        public Map<String, String> theme;

        /**
         * The merchant's enabled payment methods, in their configured order. The same list the
         * Config Hub's Live Portal preview draws its method tabs from.
         */
        @AuraEnabled
        public List<String> paymentMethods = new List<String>();

        /**
         * Which gateway this merchant is actually on, and the two values the payer's own browser
         * needs to tokenise a card - the same trust level as a Stripe publishable key, never a
         * secret. Null (not blank) when no gateway is active yet, so the surface can fall back to
         * its Stripe-mounting default rather than reading an empty string as a real gateway name.
         */
        @AuraEnabled
        public String gatewayName;
        /** Stripe's publishable key, or Authorize.Net's Public Client Key - Gateway_Connection__c.Publishable_Key__c either way. */
        @AuraEnabled
        public String gatewayPublicKey;
        @AuraEnabled
        public String gatewayEnvironment;
        /**
         * Authorize.Net's API Login ID. Public by Authorize.Net's own design - it is meant to sit in
         * a button's data attribute in the payer's browser - unlike Authorize_Net_Transaction_Key__c,
         * which never leaves Apex. Null for every other gateway.
         */
        @AuraEnabled
        public String authorizeNetApiLoginId;

        /**
         * The whole appearance of the page: theme, chrome, typography and the merchant's arranged
         * section and row order.
         *
         * Built by PayForceCheckoutDesign, which is also what the Guest checkout and the Config Hub
         * preview build from. One resolver for all three is why a merchant's design and a payer's
         * checkout cannot drift apart.
         *
         * `theme` above is the same map and stays populated, so any placement predating the surface
         * keeps working.
         */
        @AuraEnabled
        public PayForceCheckoutDesign.Surface design;
    }

    // ------------------------------------------------------------------ user facing messages
    // Exact contract wording. Do not reword - PayForceCheckoutControllerTest asserts on every one.

    private static final String INVALID_LINK_MESSAGE = 'This payment link is not valid.';

    /**
     * A signed-in payer whose account cannot see the payment behind the token.
     *
     * Deliberately separate from INVALID_LINK_MESSAGE. To an authenticated payer those two are the
     * same screen but not the same problem, and telling someone their link is broken when the link
     * is fine and their account simply cannot reach the record sends them to the wrong person for
     * help - and hides a permissions gap from whoever set the site up.
     */
    private static final String NO_ACCESS_MESSAGE =
        'This payment is not available to the account you are signed in with. ' +
        'Sign in with the account the payment was sent to, or ask the sender to give that account access.';
    private static final String INACTIVE_LINK_MESSAGE = 'This payment link is no longer active.';
    private static final String EXPIRED_LINK_MESSAGE = 'This payment link has expired.';
    private static final String USED_LINK_MESSAGE = 'This payment link has already been used.';

    // ------------------------------------------------------------------ picklist values

    private static final String LINK_STATUS_ACTIVE = 'Active';
    private static final String REQUEST_STATUS_PAID = 'Paid';
    private static final String PAYMENT_STATUS_AUTHORIZED = 'Authorized';
    private static final String PAYMENT_STATUS_CAPTURED = 'Captured';
    /**
     * What Stripe reports once the money has actually been taken: succeeded on a PaymentIntent, paid
     * on a hosted Checkout Session. A session that only held the card reports unpaid.
     */
    private static final Set<String> GATEWAY_STATUS_TAKEN = new Set<String>{ 'succeeded', 'paid' };
    private static final String PAYMENT_STATUS_FAILED = 'Failed';
    /**
     * ACH microdeposit verification: Stripe has accepted the bank account but nothing has been
     * authorised or held yet - see pendingVerification's own header on why this is the one outcome
     * that is neither Authorized nor Failed.
     */
    private static final String PAYMENT_STATUS_PENDING = 'Pending';
    private static final String CAPTURE_TYPE_MANUAL = 'Manual';
    private static final String CAPTURE_TYPE_AUTO = 'Auto';
    private static final String INITIATION_CHANNEL_PAYMENT_LINK = 'Payment Link';
    private static final String PAYMENT_METHOD_TYPE_CREDIT_CARD = 'Credit Card';
    /*
     * Every value Payment__c.Payment_Method_Type__c's restricted picklist actually defines. The
     * checkout surface only ever shows four of these as chips today, but the merchant configures
     * that chip list themselves (Site_Configuration__c) - matching the field's full value set here,
     * rather than just today's four labels, means a merchant enabling a fifth chip later is not
     * silently mislabelled Credit Card again. A value from outside this set is never written: the
     * picklist would reject the whole insert rather than clamp it, so resolveMethodType filters
     * before Database DML ever sees it.
     */
    private static final Set<String> ALLOWED_METHOD_TYPES = new Set<String>{
        PAYMENT_METHOD_TYPE_CREDIT_CARD, 'Debit Card', 'ACH', 'Apple Pay',
        'Google Pay', 'PayPal', 'Bank Transfer', 'Cash', 'UPI',
        // Razorpay's own window reports which of these the payer used - see persistRazorpayPayment.
        'Net Banking', 'Wallet', 'Pay Later'
    };
    /** Payment__c.Payment_Type__c - added for the Recurring Payment feature. Every Payment__c this
     *  controller writes settles a Payment_Link__c, whether raised on demand or by a Scheduled
     *  request's link, so Generate Link is correct for all of them. */
    private static final String PAYMENT_TYPE_GENERATE_LINK = 'Generate Link';
    private static final String AUDIT_EVENT_PAYMENT_PROCESSED = 'Payment Processed';
    /** Written unprefixed, matching every other audit caller. The org namespace is never added in source. */
    private static final String PAYMENT_OBJECT_API_NAME = 'Payment__c';
    private static final String DEFAULT_CURRENCY_CODE = 'USD';
    private static final String DEFAULT_LAYOUT = 'Single Card';

    // ------------------------------------------------------------------ the Inverted theme

    private static final String THEME_KEY_GROUND = 'ground';
    private static final String THEME_KEY_CARD = 'card';
    private static final String THEME_KEY_INK = 'ink';
    private static final String THEME_KEY_MUTED = 'muted';
    private static final String THEME_KEY_ACCENT = 'accent';
    private static final String THEME_KEY_FONT = 'font';

    /** Page ground, and the ink on the card. */
    /* The label on the pay button; read off the accent it sits on, never picked by hand. */
    private static final String THEME_KEY_BTN_INK = 'btnInk';

    /* The two audiences a link can be raised for; matches Payment_Link__c.Recipient_User_Type__c. */
    /* The internal checkout tab, namespaced. Deployed as GatewayForce__PayForce_Checkout. */
    private static final String INTERNAL_CHECKOUT_PATH = '/lightning/n/GatewayForce__PayForce_Checkout';

    private static final String COMMUNITY_AUDIENCE = 'Community';
    private static final String GUEST_USER_TYPE = 'Guest';
    /** UserInfo.getUserType() for a member of staff. Everything else signed in is an external payer. */
    private static final String INTERNAL_USER_TYPE = 'Standard';

    private static final String DEFAULT_GROUND = '#F7F8F0';
    /** Card surface, and the button label. */
    private static final String DEFAULT_CARD = '#355872';
    /** Button fill, hairlines, sheen. */
    private static final String DEFAULT_ACCENT = '#9CD5FF';
    /** Orbit body and muted labels. Decorative only - 2.32:1 on ivory, so it never carries text. */
    private static final String DEFAULT_MUTED = '#7AAACE';

    /** Experience Cloud CSP blocks Google Fonts, so every resolution lands on a system stack. */
    private static final String SYSTEM_FONT_STACK = '-apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, Helvetica, Arial, sans-serif';

    private static final Map<String, String> FONT_STACK_BY_FAMILY = new Map<String, String>{
        'inter' => SYSTEM_FONT_STACK,
        'manrope' => SYSTEM_FONT_STACK,
        'salesforce sans' => SYSTEM_FONT_STACK,
        'georgia' => 'Georgia, "Times New Roman", serif',
        'arial' => 'Arial, Helvetica, sans-serif',
        'helvetica' => 'Helvetica, Arial, sans-serif',
        'roboto' => 'Roboto, Arial, sans-serif'
    };

    /** A colour is a three or six digit hex literal and nothing else. Everything else is discarded. */
    private static final Pattern HEX_COLOUR = Pattern.compile('^#(?:[0-9A-Fa-f]{3}|[0-9A-Fa-f]{6})$');

    // ------------------------------------------------------------------ local failure codes
    // Short enough for Payment__c.Gateway_Response_Code__c (Text 50) even though the rejection
    // codes below never reach a record - no Payment__c is written when the gateway is never called.

    private static final String LINK_REJECTED_CODE = 'LINK_REJECTED';
    private static final String GATEWAY_UNAVAILABLE_CODE = 'GATEWAY_UNAVAILABLE';

    /** Deployed field lengths on Payment__c. */
    private static final Integer RESPONSE_CODE_MAX_LENGTH = 50;
    private static final Integer TRANSACTION_TOKEN_MAX_LENGTH = 255;
    private static final Integer STRIPE_ID_MAX_LENGTH = 255; // Stripe_Customer_Id__c / Stripe_Payment_Method_Id__c
    private static final Integer ERROR_MESSAGE_MAX_LENGTH = 32768;
    private static final Integer PAYER_NAME_MAX_LENGTH = 255;

    /** Lazily described, so the picklist stays the single source of truth for legal currencies. */
    private static Set<String> paymentCurrencyValues;

    // ------------------------------------------------------------------ getCheckoutContext

    /**
     * Resolves everything the checkout page renders from the opaque link token alone.
     *
     * Validation order, exactly as the contract specifies:
     *   1. blank token                                            -> not valid
     *   2. no matching Payment_Link__c                            -> not valid
     *   3. Status__c is not Active                                -> no longer active
     *   4. Expiry_Date__c is in the past                          -> expired
     *   5. Use_Count__c at or above Max_Allowed_Uses__c when set  -> already used
     *
     * Never throws. A rejection is a populated invalidReason with valid false.
     */
    @AuraEnabled(cacheable=true)
    public static CheckoutContext getCheckoutContext(String linkToken) {
        CheckoutContext context = new CheckoutContext();
        context.valid = false;
        context.captureType = CAPTURE_TYPE_AUTO;
        context.design = PayForceCheckoutDesign.build(null);
        context.theme = context.design.theme;
        context.layout = context.design.layout;

        try {
            if (String.isBlank(linkToken)) {
                context.invalidReason = INVALID_LINK_MESSAGE;
                return context;
            }

            Payment_Link__c link = findLinkByToken(linkToken);
            if (link == null) {
                /*
                 * Nothing came back. For a Guest that means the token is not a token we minted.
                 * For a signed-in payer it usually means something else entirely: the row exists
                 * but their account cannot see it. Community licences do not read these objects by
                 * default - a Customer Community user reaches no Payment_Link__c at all without a
                 * sharing set or sharing rule for it - and that is a setup gap, not a bad link.
                 *
                 * There is no way to tell the two apart from inside this query, because the query
                 * is the thing being limited. So the message follows who is asking: an
                 * unauthenticated visitor is told the link is not valid, and a signed-in payer is
                 * told their account cannot reach it, which is the answer that is actually useful
                 * to them and to whoever has to fix it.
                 */
                context.invalidReason = isExternalPayer() ? NO_ACCESS_MESSAGE : INVALID_LINK_MESSAGE;
                return context;
            }

            /*
             * No check on the record this was raised from, deliberately.
             *
             * An earlier version refused the payment when the payer could not read that record.
             * That holds only while the record is the payer's own Account, and stops holding the
             * moment a link is raised from an Opportunity, a Quote or anything else internal - the
             * payer would never have access to those, and every one of them would be turned away
             * from a payment that is genuinely theirs.
             *
             * Nothing here needs that record anyway. Source_Record__c carries the name, taken when
             * the link was raised by someone who could see it, and the checkout renders from the
             * request. The token is what authorises this page; access to an internal record is not
             * and never was the same question.
             */

            // Branding is resolved before the validity gate so that an expired or spent link still
            // renders in the merchant's colours. Colours are not sensitive; the order details are.
            Site_Configuration__c configuration = resolveSiteConfiguration(link);
            /*
             * One resolver for both audiences AND for the Config Hub preview. See
             * PayForceCheckoutDesign: theme and layout are read back off the surface rather than
             * computed here, so this controller cannot disagree with what the merchant designed.
             */
            context.design = PayForceCheckoutDesign.build(configuration);
            context.theme = context.design.theme;
            context.layout = context.design.layout;

            String rejectionReason = invalidReasonFor(link);
            if (rejectionReason != null) {
                context.invalidReason = rejectionReason;
                return context;
            }

            context.valid = true;
            Merchant__c merchant = resolveMerchant(link);
            context.merchantName = (merchant == null) ? null : merchant.Name;
            context.currencyCode = resolveCurrencyCode(link);
            context.invoiceReference = resolveInvoiceReference(link);
            if (link.Payment_Request__r != null) {
                context.amount = link.Payment_Request__r.Amount__c;
                context.dueDate = link.Payment_Request__r.Due_Date__c;
                context.expiresOn = link.Expiry_Date__c;
                context.relatedRecordId = link.Payment_Request__r.Related_Record_Id__c;
                applyEmiPlan(context, link.Payment_Request__r);
            }
            /*
             * The Community gate.
             *
             * The component has always had the redirect; nothing ever set the flag that triggers
             * it, so a Community link behaved exactly like a Guest one and only the Experience
             * site's own site-wide login setting stood in the way. That is not a per-link rule,
             * and it is the wrong place for one.
             */
            context.requiresLogin = isCommunityLink(link) && isUnauthenticated();
            context.paymentMethods = enabledMethodsFor(resolveMerchantId(link), context.currencyCode);
            context.experienceSiteUrl = siteUrlFor(resolveMerchantId(link));
            applyGatewayInfo(context, resolveMerchantId(link));
            return context;
        } catch (Exception e) {
            // A checkout page must never render a stack trace to a guest. Degrade to the generic
            // rejection and leave the diagnosis in the debug log.
            System.debug(
                LoggingLevel.ERROR,
                'PayForceCheckoutController.getCheckoutContext failed - ' + e.getTypeName() + ': ' + e.getMessage()
            );
            context.valid = false;
            context.invalidReason = INVALID_LINK_MESSAGE;
            context.merchantName = null;
            context.amount = null;
            context.currencyCode = null;
            context.invoiceReference = null;
            context.dueDate = null;
            context.expiresOn = null;
            context.relatedRecordId = null;
            /*
             * Cleared too. The gate is set just before the return, so a failure in siteUrlFor
             * would otherwise leave requiresLogin true and march a payer off to sign in for a
             * link this branch has already decided to refuse.
             */
            context.requiresLogin = false;
            context.experienceSiteUrl = null;
            return context;
        }
    }

    /**
     * Tells the page which gateway it is rendering for, so payforceCheckoutSurface can mount the
     * right instrument - Stripe Elements or Authorize.Net's AcceptUI - without either checkout page
     * having to know the difference.
     *
     * Deliberately swallows GatewayException: a merchant with no active connection still gets a
     * rendered checkout page (amount, merchant name, theme), it will simply fail cleanly the moment
     * the payer tries to pay - the same "No active gateway connection" message authorizePayment's
     * own resolveActiveGateway already gives.
     */
    private static void applyGatewayInfo(CheckoutContext context, Id merchantId) {
        try {
            Gateway_Connection__c gateway = PayForceGatewayService.resolveActiveGateway(merchantId);
            context.gatewayName = gateway.Gateway_Name__c;
            context.gatewayPublicKey = gateway.Publishable_Key__c;
            context.gatewayEnvironment = gateway.Environment__c;
            if ('Authorize.Net'.equalsIgnoreCase(gateway.Gateway_Name__c)) {
                context.authorizeNetApiLoginId = gateway.Authorize_Net_Api_Login_Id__c;
            }
            // Only what the active gateway can take: a merchant's rows outlive a gateway switch, so an old
            // gateway's methods would otherwise still be offered - see PayForceConfigController.narrowToGateway.
            context.paymentMethods = PayForceConfigController.narrowToGateway(
                gateway.Gateway_Name__c, context.paymentMethods
            );
            if (PayForcePayPalAdapter.GATEWAY_NAME.equalsIgnoreCase(gateway.Gateway_Name__c)) {
                /*
                 * The Client ID travels through the same field Stripe's publishable key already
                 * uses - it is the same kind of value, safe for the payer's browser to hold, needed
                 * so payforceGatewayLoader can load the PayPal SDK and mount Card Fields. The
                 * Secret is never read here and never leaves PayPal_Client_Secret__c.
                 */
                context.gatewayPublicKey = gateway.PayPal_Client_Id__c;
            }
        } catch (PayForceGatewayService.GatewayException e) {
            // No active connection. context.gatewayName stays null; see the header above.
        }
    }

    // ------------------------------------------------------------------ authorizePayment

    /**
     * Places a hold against the link's amount using an opaque payment method token.
     *
     * The token is re-validated here with the same five rules getCheckoutContext applies - a cached
     * context is not a permission, and the link may have expired or been spent since the page loaded.
     *
     * Success: a Payment__c in Authorized / Manual carrying the gateway transaction token, the link's
     * Use_Count__c incremented, the Payment_Request__c moved to Paid, and one audit row.
     * Gateway failure: a Payment__c in Failed carrying the gateway response code and error message.
     * Link rejection or an unusable gateway: a failed AuthResult, no callout, no record written.
     */
    @AuraEnabled
    public static PayForceGatewayService.AuthResult authorizePayment(String linkToken, String paymentMethodToken) {
        if (String.isBlank(linkToken)) {
            return rejection(LINK_REJECTED_CODE, INVALID_LINK_MESSAGE);
        }

        Payment_Link__c link = findLinkByToken(linkToken);
        if (link == null) {
            return rejection(LINK_REJECTED_CODE, INVALID_LINK_MESSAGE);
        }

        String linkRejection = invalidReasonFor(link);
        if (linkRejection != null) {
            return rejection(LINK_REJECTED_CODE, linkRejection);
        }

        Decimal amount = (link.Payment_Request__r == null) ? null : link.Payment_Request__r.Amount__c;
        String currencyCode = resolveCurrencyCode(link);

        // Explicitly seeded to null: both are assigned inside the try below, and the Apex definite
        // assignment check does not always accept a variable whose only write is in a try block.
        Gateway_Connection__c gateway = null;
        PayForceGatewayService.AuthResult result = null;
        try {
            // Resolved here as well as inside authorize() because the Payment__c row has to record
            // which connection took the transaction. Two selective queries, neither in a loop.
            gateway = PayForceGatewayService.resolveActiveGateway(resolveMerchantId(link));
            // The link token scopes the idempotency key. One link is one payment, so a retry of
            // this checkout is recognised while a different payer's identical amount is not.
            result = PayForceGatewayService.authorize(
                resolveMerchantId(link), amount, currencyCode, paymentMethodToken, link.Link_Token__c
            );
        } catch (PayForceGatewayService.GatewayException e) {
            // The platform could not even attempt a request - no gateway, no named credential, no
            // amount, no instrument token. Nothing was charged, so nothing is recorded.
            return rejection(GATEWAY_UNAVAILABLE_CODE, e.getMessage());
        }

        // Before any DML: this may call out to Stripe, and persistOutcome's insert must not be
        // sitting in the transaction while a second callout is still in flight.
        PayForceAutoCapture.attempt(gateway, result);
        persistOutcome(link, gateway, amount, currencyCode, result);
        return result;
    }

    // ------------------------------------------------------------------ Braintree

    /**
     * Hands the page a Braintree client token for this link. The token starts Braintree's browser SDK,
     * which mounts Hosted Fields (cards) and the us-bank-account component (ACH) on our own page; what the
     * payer types never reaches Apex - only the single-use nonce Braintree's iframes return, which then goes
     * through authorizePayment / authorizeBankPayment exactly as an Authorize.Net token does.
     *
     * Same link rules as authorizePayment. Not cacheable: it calls out to Braintree.
     */
    @AuraEnabled
    public static PayForceBraintreeAdapter.ClientTokenResult prepareBraintreeCheckout(String linkToken) {
        PayForceBraintreeAdapter.ClientTokenResult rejected = new PayForceBraintreeAdapter.ClientTokenResult();
        rejected.success = false;

        Payment_Link__c link = String.isBlank(linkToken) ? null : findLinkByToken(linkToken);
        if (link == null) {
            rejected.errorMessage = INVALID_LINK_MESSAGE;
            return rejected;
        }
        String linkRejection = invalidReasonFor(link);
        if (linkRejection != null) {
            rejected.errorMessage = linkRejection;
            return rejected;
        }

        Gateway_Connection__c gateway;
        try {
            gateway = PayForceGatewayService.resolveActiveGateway(resolveMerchantId(link));
        } catch (PayForceGatewayService.GatewayException e) {
            rejected.errorMessage = e.getMessage();
            return rejected;
        }
        if (!PayForceBraintreeAdapter.GATEWAY_NAME.equalsIgnoreCase(gateway.Gateway_Name__c)) {
            rejected.errorMessage = 'This checkout is not connected to Braintree.';
            return rejected;
        }
        return PayForceBraintreeAdapter.clientToken(gateway);
    }

    // ------------------------------------------------------------------ authorizeBankPayment

    /**
     * Debits a bank account (Authorize.Net eCheck) with an opaque Accept.js token - the bank sibling
     * of authorizePayment above, for a payer who picked the ACH chip.
     *
     * A separate method rather than a parameter on authorizePayment: Salesforce refuses two
     * @AuraEnabled methods of the same name, and authorizePayment's card path must stay exactly as it
     * is. Same link rules, same gateway resolution, same callout-before-DML order.
     *
     * WHAT IS DIFFERENT FROM A CARD, AND WHY
     *   - One call, no capture. A bank debit cannot be held and taken later, so
     *     PayForceGatewayService.authorizeBank sends a single authCaptureTransaction and
     *     PayForceAutoCapture is NOT run: priorAuthCaptureTransaction on an eCheck is refused, and
     *     the "capture failed" note it would write would be false.
     *   - Success is Pending, never Captured. The debit is accepted for processing and settles in a
     *     few business days; it can still be returned afterwards. Captured would fire the receipt
     *     e-mail and the mapped-amount decrement for money that has not arrived, so the payment waits
     *     as Pending until something reports it settled - see persistBankPayment.
     *   - US dollars only, which is what eCheck accepts.
     *
     * @param payerName the account holder name the payer typed; a display label, as on a card.
     * @param bankName what the payer typed, or blank; reaches Authorize.Net as the order description.
     */
    @AuraEnabled
    public static PayForceGatewayService.AuthResult authorizeBankPayment(
        String linkToken, String paymentMethodToken, String payerName, String bankName
    ) {
        if (String.isBlank(linkToken)) {
            return rejection(LINK_REJECTED_CODE, INVALID_LINK_MESSAGE);
        }

        Payment_Link__c link = findLinkByToken(linkToken);
        if (link == null) {
            return rejection(LINK_REJECTED_CODE, INVALID_LINK_MESSAGE);
        }

        String linkRejection = invalidReasonFor(link);
        if (linkRejection != null) {
            return rejection(LINK_REJECTED_CODE, linkRejection);
        }

        Decimal amount = (link.Payment_Request__r == null) ? null : link.Payment_Request__r.Amount__c;
        String currencyCode = resolveCurrencyCode(link);
        if (!BANK_PAYMENT_CURRENCY.equalsIgnoreCase(currencyCode)) {
            return rejection(LINK_REJECTED_CODE, 'Bank (ACH) payments can only be made in US dollars. Please choose a card.');
        }

        Gateway_Connection__c gateway = null;
        PayForceGatewayService.AuthResult result = null;
        try {
            gateway = PayForceGatewayService.resolveActiveGateway(resolveMerchantId(link));
            result = PayForceGatewayService.authorizeBank(
                resolveMerchantId(link), amount, currencyCode, paymentMethodToken, bankName
            );
        } catch (PayForceGatewayService.GatewayException e) {
            return rejection(GATEWAY_UNAVAILABLE_CODE, e.getMessage());
        }

        // No PayForceAutoCapture.attempt: there is nothing to capture. See the method header.
        persistBankPayment(link, gateway, amount, currencyCode, result, payerName);
        return result;
    }

    /** The one currency an eCheck accepts. */
    private static final String BANK_PAYMENT_CURRENCY = 'USD';

    /**
     * Writes the outcome of a bank debit. Called only after the callout has returned, so no DML is
     * pending when it goes out.
     *
     * Accepted: a Payment__c in PENDING (Capture_Type Auto), the link spent and the request moved to
     * Paid. Spent, unlike a Stripe payment awaiting bank verification, because here the debit really
     * has been submitted - leaving the link live would let the payer pay twice. Refused: Failed, with
     * the gateway's code and message, and the link left alone.
     *
     * Nothing promotes Pending to Captured yet. There is no Authorize.Net webhook and no poller, so
     * until one exists an operator sets Status__c to Captured when Authorize.Net shows the
     * transaction settled; the Payment__c trigger then fires the receipt and the mapped-amount update
     * exactly as for any other capture.
     */
    private static void persistBankPayment(
        Payment_Link__c link,
        Gateway_Connection__c gateway,
        Decimal amount,
        String currencyCode,
        PayForceGatewayService.AuthResult result,
        String payerName
    ) {
        Boolean accepted = (result != null && result.success == true);

        Payment__c payment = new Payment__c(
            Status__c = accepted ? PAYMENT_STATUS_PENDING : PAYMENT_STATUS_FAILED,
            Capture_Type__c = accepted ? CAPTURE_TYPE_AUTO : CAPTURE_TYPE_MANUAL,
            Amount__c = amount,
            Merchant__c = resolveMerchantId(link),
            Gateway_Connection__c = (gateway == null) ? null : gateway.Id,
            Initiation_Channel__c = INITIATION_CHANNEL_PAYMENT_LINK,
            Payment_Method_Type__c = resolveMethodType('ACH'),
            Processed_Date__c = System.now(),
            Payment_Type__c = PAYMENT_TYPE_GENERATE_LINK,
            Payment_Link__c = link.Id
        );
        if (isSupportedPaymentCurrency(currencyCode)) {
            payment.Currency__c = currencyCode;
        }
        String normalizedPayerName = String.isBlank(payerName) ? null : payerName.trim();
        if (normalizedPayerName != null) {
            payment.Payer_Name__c = truncate(normalizedPayerName, PAYER_NAME_MAX_LENGTH);
        }
        if (link.Payment_Request__r != null) {
            payment.Related_Record_Id__c = link.Payment_Request__r.Related_Record_Id__c;
        }
        if (accepted) {
            payment.Gateway_Transaction_Token__c = truncate(result.transactionToken, TRANSACTION_TOKEN_MAX_LENGTH);
        } else {
            payment.Gateway_Response_Code__c = truncate(result == null ? null : result.responseCode, RESPONSE_CODE_MAX_LENGTH);
            payment.Gateway_Error_Message__c = truncate(result == null ? null : result.errorMessage, ERROR_MESSAGE_MAX_LENGTH);
        }

        // The insert stands on its own and the bookkeeping after it may fail - see persistOutcome.
        try {
            insert payment;
            result.paymentId = payment.Id;
        } catch (Exception e) {
            System.debug(
                LoggingLevel.ERROR,
                'Could not record the bank payment for link ' + link.Id + ' - ' + e.getTypeName() + ': ' + e.getMessage()
            );
        }

        // Direct and synchronous for a Community payer, exactly as persistOutcome does it.
        if (accepted && payment.Id != null) {
            try {
                PayForceSettlementHandler.handle(new List<PayForce_Settlement__e>{
                    new PayForce_Settlement__e(Payment_Link_Id__c = link.Id, Payment_Id__c = payment.Id)
                });
            } catch (Exception e) {
                System.debug(
                    LoggingLevel.ERROR,
                    'Could not settle payment link ' + link.Id + ' directly: ' + e.getTypeName() + ': ' + e.getMessage() +
                        ' The payment is recorded; the link use count and request status are not.'
                );
            }
        }

        PayForceAuditLogger.log(
            AUDIT_EVENT_PAYMENT_PROCESSED,
            payment.Id,
            PAYMENT_OBJECT_API_NAME,
            (accepted ? 'ACH debit submitted, pending settlement: ' : 'ACH debit failed: ') + currencyCode + ' ' +
                String.valueOf(amount) + ' on payment link ' + link.Name + ' through ' +
                ((gateway == null) ? 'unknown gateway' : gateway.Name) + '. ' +
                (accepted
                    ? 'Gateway transaction token: ' + result.transactionToken + '.'
                    : 'Gateway response code: ' + (result == null ? null : result.responseCode) + '.')
        );
    }

    // ------------------------------------------------------------------ PayPal

    /**
     * Opens a PayPal order for this link and returns the approval URL to send the payer to - the
     * "redirect or approval" step PayPal's checkout needs in place of an opaque payment method
     * token, since PayPal never hands this page an instrument the way Stripe Elements or Accept.js
     * do. Mirrors startCheckout's returnUrl-supplied-by-the-page contract; unlike Stripe's hosted
     * page this is a full top-level redirect, so returnUrl is the checkout page's own address and
     * PayPal appends its own token/PayerID query params onto it once the payer approves.
     *
     * @param channel  PayForcePayPalAdapter.CHANNEL_REDIRECT or CHANNEL_CARD (Card Fields). A blank
     *                 value is treated as CHANNEL_REDIRECT. Not overloaded onto the original
     *                 two-argument signature - Apex refuses to deploy two @AuraEnabled methods of
     *                 the same name - so every caller passes it explicitly.
     */
    @AuraEnabled
    public static PayForcePayPalAdapter.OrderResult createPayPalOrder(String linkToken, String returnUrl, String channel) {
        PayForcePayPalAdapter.OrderResult rejected = new PayForcePayPalAdapter.OrderResult();
        rejected.success = false;

        if (String.isBlank(linkToken)) {
            rejected.errorMessage = INVALID_LINK_MESSAGE;
            return rejected;
        }
        Payment_Link__c link = findLinkByToken(linkToken);
        if (link == null) {
            rejected.errorMessage = INVALID_LINK_MESSAGE;
            return rejected;
        }
        String linkRejection = invalidReasonFor(link);
        if (linkRejection != null) {
            rejected.errorMessage = linkRejection;
            return rejected;
        }

        Decimal amount = (link.Payment_Request__r == null) ? null : link.Payment_Request__r.Amount__c;
        if (amount == null || amount <= 0) {
            rejected.errorMessage = 'This link has no amount to charge.';
            return rejected;
        }
        String currencyCode = resolveCurrencyCode(link);

        // Same fallback order startCheckout uses: the caller's own address, then the configured
        // Experience site, and only then the internal tab.
        String base = returnUrl;
        if (String.isBlank(base)) {
            base = siteUrlFor(resolveMerchantId(link));
        }
        if (String.isBlank(base)) {
            base = URL.getOrgDomainUrl().toExternalForm() + INTERNAL_CHECKOUT_PATH;
        }
        String joiner = base.contains('?') ? '&' : '?';
        String success = base + joiner + 'c__paypal=1';
        String cancel = base + joiner + 'c__paypalcancelled=1';

        try {
            return PayForceGatewayService.createPayPalOrder(
                resolveMerchantId(link), amount, currencyCode, linkToken, success, cancel,
                String.isBlank(channel) ? PayForcePayPalAdapter.CHANNEL_REDIRECT : channel
            );
        } catch (PayForceGatewayService.GatewayException e) {
            rejected.errorMessage = e.getMessage();
            return rejected;
        }
    }

    /**
     * Takes the money for a PayPal order the payer has just approved, and records the outcome.
     *
     * No PayForceAutoCapture.attempt here: PayPal's intent=CAPTURE order already asked for the money
     * the moment PayForceGatewayService.capturePayPalOrder returns - there is no separate held state
     * to capture afterwards, the same single-step shape authorizeBankPayment already established
     * for an eCheck.
     */
    @AuraEnabled
    public static PayForceGatewayService.AuthResult capturePayPalOrder(String linkToken, String payPalOrderId) {
        if (String.isBlank(linkToken) || String.isBlank(payPalOrderId)) {
            return rejection(LINK_REJECTED_CODE, INVALID_LINK_MESSAGE);
        }
        Payment_Link__c link = findLinkByToken(linkToken);
        if (link == null) {
            return rejection(LINK_REJECTED_CODE, INVALID_LINK_MESSAGE);
        }
        String linkRejection = invalidReasonFor(link);
        if (linkRejection != null) {
            return rejection(LINK_REJECTED_CODE, linkRejection);
        }

        Decimal amount = (link.Payment_Request__r == null) ? null : link.Payment_Request__r.Amount__c;
        String currencyCode = resolveCurrencyCode(link);

        Gateway_Connection__c gateway = null;
        PayForceGatewayService.AuthResult result = null;
        try {
            gateway = PayForceGatewayService.resolveActiveGateway(resolveMerchantId(link));
            result = PayForceGatewayService.capturePayPalOrder(resolveMerchantId(link), payPalOrderId);
        } catch (PayForceGatewayService.GatewayException e) {
            return rejection(GATEWAY_UNAVAILABLE_CODE, e.getMessage());
        }

        persistPayPalPayment(link, gateway, amount, currencyCode, result);
        return result;
    }

    /**
     * Writes the outcome of a PayPal capture. Accepted and COMPLETED: a Payment__c straight to
     * Captured (Capture_Type Auto) - the money really has been taken, unlike an ACH debit's Pending
     * wait. Accepted but PENDING (PayPal's own further-review state, rare): recorded Pending, exactly
     * as an ACH debit is, so the receipt e-mail and mapped-amount decrement wait for a real capture.
     * Either way the link is spent and the request moved to Paid - re-approving on PayPal cannot be
     * retried against the same link once an order has been captured against it.
     */
    private static void persistPayPalPayment(
        Payment_Link__c link, Gateway_Connection__c gateway, Decimal amount, String currencyCode,
        PayForceGatewayService.AuthResult result
    ) {
        Boolean accepted = (result != null && result.success == true);
        Boolean stillPending = accepted && 'PENDING'.equalsIgnoreCase(result.responseCode);

        Payment__c payment = new Payment__c(
            Status__c = accepted ? (stillPending ? PAYMENT_STATUS_PENDING : PAYMENT_STATUS_CAPTURED) : PAYMENT_STATUS_FAILED,
            Capture_Type__c = CAPTURE_TYPE_AUTO,
            Amount__c = amount,
            Merchant__c = resolveMerchantId(link),
            Gateway_Connection__c = (gateway == null) ? null : gateway.Id,
            Initiation_Channel__c = INITIATION_CHANNEL_PAYMENT_LINK,
            Payment_Method_Type__c = resolveMethodType('PayPal'),
            Processed_Date__c = System.now(),
            Payment_Type__c = PAYMENT_TYPE_GENERATE_LINK,
            Payment_Link__c = link.Id
        );
        if (isSupportedPaymentCurrency(currencyCode)) {
            payment.Currency__c = currencyCode;
        }
        if (link.Payment_Request__r != null) {
            payment.Related_Record_Id__c = link.Payment_Request__r.Related_Record_Id__c;
        }
        if (accepted) {
            payment.Gateway_Transaction_Token__c = truncate(result.transactionToken, TRANSACTION_TOKEN_MAX_LENGTH);
        } else {
            payment.Gateway_Response_Code__c = truncate(result == null ? null : result.responseCode, RESPONSE_CODE_MAX_LENGTH);
            payment.Gateway_Error_Message__c = truncate(result == null ? null : result.errorMessage, ERROR_MESSAGE_MAX_LENGTH);
        }

        try {
            insert payment;
            result.paymentId = payment.Id;
        } catch (Exception e) {
            System.debug(
                LoggingLevel.ERROR,
                'Could not record the PayPal payment for link ' + link.Id + ' - ' + e.getTypeName() + ': ' + e.getMessage()
            );
        }

        if (accepted && payment.Id != null) {
            try {
                PayForceSettlementHandler.handle(new List<PayForce_Settlement__e>{
                    new PayForce_Settlement__e(Payment_Link_Id__c = link.Id, Payment_Id__c = payment.Id)
                });
            } catch (Exception e) {
                System.debug(
                    LoggingLevel.ERROR,
                    'Could not settle payment link ' + link.Id + ' directly: ' + e.getTypeName() + ': ' + e.getMessage() +
                        ' The payment is recorded; the link use count and request status are not.'
                );
            }
        }

        PayForceAuditLogger.log(
            AUDIT_EVENT_PAYMENT_PROCESSED,
            payment.Id,
            PAYMENT_OBJECT_API_NAME,
            (accepted ? 'PayPal payment captured: ' : 'PayPal payment failed: ') + currencyCode + ' ' +
                String.valueOf(amount) + ' on payment link ' + link.Name + ' through ' +
                ((gateway == null) ? 'unknown gateway' : gateway.Name) + '. ' +
                (accepted
                    ? 'Gateway transaction token: ' + result.transactionToken + '.'
                    : 'Gateway response code: ' + (result == null ? null : result.responseCode) + '.')
        );
    }

    // ------------------------------------------------------------------ Razorpay

    /**
     * Opens a Razorpay Order for this link and hands the page what Razorpay Checkout needs to open its
     * payment window over this same page. Razorpay has no embedded card fields - the payer pays inside
     * Razorpay's own window (cards, UPI, netbanking, wallets) - so this order stands in for the payment
     * method token every other gateway's page mints.
     *
     * The amount and currency come from the link, never from the browser, and the order carries the link's
     * own name as its receipt so confirmRazorpayPayment can prove a payment belongs to THIS link.
     */
    @AuraEnabled
    public static PayForceRazorpayAdapter.OrderResult prepareRazorpayCheckout(String linkToken) {
        PayForceRazorpayAdapter.OrderResult rejected = new PayForceRazorpayAdapter.OrderResult();
        rejected.success = false;

        Payment_Link__c link = String.isBlank(linkToken) ? null : findLinkByToken(linkToken);
        if (link == null) {
            rejected.errorMessage = INVALID_LINK_MESSAGE;
            return rejected;
        }
        String linkRejection = invalidReasonFor(link);
        if (linkRejection != null) {
            rejected.errorMessage = linkRejection;
            return rejected;
        }
        Decimal amount = (link.Payment_Request__r == null) ? null : link.Payment_Request__r.Amount__c;
        if (amount == null || amount <= 0) {
            rejected.errorMessage = 'This link has no amount to charge.';
            return rejected;
        }
        try {
            return PayForceGatewayService.createRazorpayOrder(
                resolveMerchantId(link), amount, resolveCurrencyCode(link), link.Name
            );
        } catch (PayForceGatewayService.GatewayException e) {
            rejected.errorMessage = e.getMessage();
            return rejected;
        }
    }

    /**
     * Verifies and records a payment the payer has just made in Razorpay's window.
     *
     * What the browser sends - an order id, a payment id and a signature - proves nothing by itself: the
     * server checks the signature, asks Razorpay what the order and payment really are, and compares both
     * with what this link asks for (PayForceRazorpayAdapter.confirm). Only then is a Payment__c written.
     *
     * No PayForceAutoCapture.attempt: confirm takes the money itself when Razorpay only held it, so the
     * payment is Captured by the time this records it - the same single-step shape as PayPal's.
     */
    @AuraEnabled
    public static PayForceGatewayService.AuthResult confirmRazorpayPayment(
        String linkToken, String razorpayOrderId, String razorpayPaymentId, String razorpaySignature, String payerName
    ) {
        if (String.isBlank(linkToken) || String.isBlank(razorpayOrderId) || String.isBlank(razorpayPaymentId)) {
            return rejection(LINK_REJECTED_CODE, INVALID_LINK_MESSAGE);
        }
        Payment_Link__c link = findLinkByToken(linkToken);
        if (link == null) {
            return rejection(LINK_REJECTED_CODE, INVALID_LINK_MESSAGE);
        }
        String linkRejection = invalidReasonFor(link);
        if (linkRejection != null) {
            return rejection(LINK_REJECTED_CODE, linkRejection);
        }

        Decimal amount = (link.Payment_Request__r == null) ? null : link.Payment_Request__r.Amount__c;
        String currencyCode = resolveCurrencyCode(link);

        Gateway_Connection__c gateway = null;
        PayForceGatewayService.AuthResult result = null;
        try {
            gateway = PayForceGatewayService.resolveActiveGateway(resolveMerchantId(link));
            result = PayForceGatewayService.confirmRazorpayPayment(
                resolveMerchantId(link), razorpayOrderId, razorpayPaymentId, razorpaySignature,
                amount, currencyCode, link.Name
            );
        } catch (PayForceGatewayService.GatewayException e) {
            return rejection(GATEWAY_UNAVAILABLE_CODE, e.getMessage());
        }

        // A request that never matched a real payment of this link (a bad signature, another order's
        // payment, an unreachable Razorpay) is answered but not recorded: there is nothing to put on a
        // Payment__c, and a Failed row per forged request would only be noise. A payment Razorpay itself
        // refused DOES carry its id, and is recorded Failed.
        if (result != null && result.success != true && String.isBlank(result.transactionToken)) {
            return result;
        }
        persistRazorpayPayment(link, gateway, amount, currencyCode, result, payerName);
        return result;
    }

    /**
     * Writes the outcome of a Razorpay payment: Captured on acceptance, with the method the payer really
     * used (card, UPI, netbanking, wallet) - Razorpay only says once the payment exists - or Failed with
     * Razorpay's reason. Mirrors persistPayPalPayment: the link is spent and the request moved to Paid.
     */
    private static void persistRazorpayPayment(
        Payment_Link__c link, Gateway_Connection__c gateway, Decimal amount, String currencyCode,
        PayForceGatewayService.AuthResult result, String payerName
    ) {
        Boolean accepted = (result != null && result.success == true);

        Payment__c payment = new Payment__c(
            Status__c = accepted ? PAYMENT_STATUS_CAPTURED : PAYMENT_STATUS_FAILED,
            Capture_Type__c = CAPTURE_TYPE_AUTO,
            Amount__c = amount,
            Merchant__c = resolveMerchantId(link),
            Gateway_Connection__c = (gateway == null) ? null : gateway.Id,
            Initiation_Channel__c = INITIATION_CHANNEL_PAYMENT_LINK,
            Payment_Method_Type__c = resolveMethodType(result == null ? null : result.paymentMethodLabel),
            Processed_Date__c = System.now(),
            Payment_Type__c = PAYMENT_TYPE_GENERATE_LINK,
            Payment_Link__c = link.Id
        );
        if (isSupportedPaymentCurrency(currencyCode)) {
            payment.Currency__c = currencyCode;
        }
        String normalizedPayerName = String.isBlank(payerName) ? null : payerName.trim();
        if (normalizedPayerName != null) {
            payment.Payer_Name__c = truncate(normalizedPayerName, PAYER_NAME_MAX_LENGTH);
        }
        if (link.Payment_Request__r != null) {
            payment.Related_Record_Id__c = link.Payment_Request__r.Related_Record_Id__c;
        }
        if (accepted) {
            payment.Gateway_Transaction_Token__c = truncate(result.transactionToken, TRANSACTION_TOKEN_MAX_LENGTH);
        } else {
            payment.Gateway_Transaction_Token__c = truncate(result == null ? null : result.transactionToken, TRANSACTION_TOKEN_MAX_LENGTH);
            payment.Gateway_Response_Code__c = truncate(result == null ? null : result.responseCode, RESPONSE_CODE_MAX_LENGTH);
            payment.Gateway_Error_Message__c = truncate(result == null ? null : result.errorMessage, ERROR_MESSAGE_MAX_LENGTH);
        }

        try {
            insert payment;
            result.paymentId = payment.Id;
        } catch (Exception e) {
            System.debug(
                LoggingLevel.ERROR,
                'Could not record the Razorpay payment for link ' + link.Id + ' - ' + e.getTypeName() + ': ' + e.getMessage()
            );
        }

        if (accepted && payment.Id != null) {
            try {
                PayForceSettlementHandler.handle(new List<PayForce_Settlement__e>{
                    new PayForce_Settlement__e(Payment_Link_Id__c = link.Id, Payment_Id__c = payment.Id)
                });
            } catch (Exception e) {
                System.debug(
                    LoggingLevel.ERROR,
                    'Could not settle payment link ' + link.Id + ' directly: ' + e.getTypeName() + ': ' + e.getMessage() +
                        ' The payment is recorded; the link use count and request status are not.'
                );
            }
        }

        PayForceAuditLogger.log(
            AUDIT_EVENT_PAYMENT_PROCESSED,
            payment.Id,
            PAYMENT_OBJECT_API_NAME,
            (accepted ? 'Razorpay payment captured: ' : 'Razorpay payment failed: ') + currencyCode + ' ' +
                String.valueOf(amount) + ' on payment link ' + link.Name + ' through ' +
                ((gateway == null) ? 'unknown gateway' : gateway.Name) + '. ' +
                (accepted
                    ? 'Gateway transaction token: ' + result.transactionToken + '.'
                    : 'Gateway response code: ' + (result == null ? null : result.responseCode) + '.')
        );
    }

    // ------------------------------------------------------------------ hosted checkout

    /**
     * Opens a Stripe-hosted payment page for this link and returns where to send the payer.
     *
     * This exists because a card field cannot live on a Lightning page: an external script is only
     * loadable from a static resource, a CSP Trusted Site cannot grant script-src, and Stripe does
     * not permit self-hosting its script. Letting Stripe render the form is not a compromise, it is
     * the stronger position - no card data and no third-party script touch anything we control.
     *
     * @param returnUrl where Stripe should send the payer back to. Supplied by the page rather than
     *                  built here, because only the page knows how it was reached.
     * @param instalments for an EMI link, the instalment numbers the payer ticked, as "1,3". Blank
     *                  - and every non-EMI link - charges the link's own amount exactly as before.
     */
    @AuraEnabled
    public static PayForceStripeAdapter.SessionResult startCheckout(
        String linkToken, String returnUrl, String instalments
    ) {
        PayForceStripeAdapter.SessionResult rejected = new PayForceStripeAdapter.SessionResult();

        if (String.isBlank(linkToken)) {
            rejected.errorMessage = INVALID_LINK_MESSAGE;
            return rejected;
        }
        Payment_Link__c link = findLinkByToken(linkToken);
        if (link == null) {
            rejected.errorMessage = INVALID_LINK_MESSAGE;
            return rejected;
        }
        String linkRejection = invalidReasonFor(link);
        if (linkRejection != null) {
            rejected.errorMessage = linkRejection;
            return rejected;
        }

        Decimal amount = (link.Payment_Request__r == null) ? null : link.Payment_Request__r.Amount__c;
        /*
         * An instalment selection replaces the amount, and only ever narrows it: amountForInstalments
         * refuses a number that is not in the plan or is already settled, so the most this can
         * charge is everything still owed. A link with no plan, or a payer who ticked nothing,
         * falls through to the link's own amount - the behaviour every other link type has.
         */
        Decimal selected = amountForInstalments(link, parseInstalments(instalments));
        if (selected != null) {
            amount = selected;
        }
        if (amount == null || amount <= 0) {
            rejected.errorMessage = 'This link has no amount to charge.';
            return rejected;
        }

        Gateway_Connection__c gateway;
        try {
            gateway = PayForceGatewayService.resolveActiveGateway(resolveMerchantId(link));
        } catch (PayForceGatewayService.GatewayException e) {
            rejected.errorMessage = e.getMessage();
            return rejected;
        }

        /*
         * Where Stripe sends the payer back.
         *
         * The caller's own address first, then the configured Experience site, and only then the
         * internal tab. The tab used to be the sole fallback and it was written without its
         * namespace - '/lightning/n/PayForce_Checkout' addresses nothing in this org, so a payer
         * who reached that branch was charged and then landed on a dead page, leaving the payment
         * unconfirmed. Named through the constant now, so the two places that build this URL
         * cannot drift apart again.
         */
        String base = returnUrl;
        if (String.isBlank(base)) {
            base = siteUrlFor(resolveMerchantId(link));
        }
        if (String.isBlank(base)) {
            base = URL.getOrgDomainUrl().toExternalForm() + INTERNAL_CHECKOUT_PATH;
        }
        String joiner = base.contains('?') ? '&' : '?';
        // Stripe substitutes the real session id into this placeholder on the way back.
        String success = base + joiner + 'c__session={CHECKOUT_SESSION_ID}';
        String cancel = base + joiner + 'c__cancelled=1';

        return PayForceStripeAdapter.createCheckoutSession(
            gateway.Named_Credential_API_Name__c, amount, resolveCurrencyCode(link),
            describeFor(link), success, cancel, linkToken
        );
    }

    /**
     * Confirms a returning payer, and only then records the payment.
     *
     * The payer arrives back over a URL they could have typed, so nothing about the redirect is
     * evidence. Stripe is asked what the session actually did and its answer is the only thing
     * written. A session that names a different link than the one on screen is refused outright -
     * that is somebody replaying somebody elses success URL against their own invoice.
     */
    @AuraEnabled
    public static PayForceGatewayService.AuthResult confirmCheckout(
        String linkToken, String sessionId, String instalments
    ) {
        if (String.isBlank(linkToken) || String.isBlank(sessionId)) {
            return rejection(LINK_REJECTED_CODE, INVALID_LINK_MESSAGE);
        }
        Payment_Link__c link = findLinkByToken(linkToken);
        if (link == null) {
            return rejection(LINK_REJECTED_CODE, INVALID_LINK_MESSAGE);
        }

        Gateway_Connection__c gateway;
        try {
            gateway = PayForceGatewayService.resolveActiveGateway(resolveMerchantId(link));
        } catch (PayForceGatewayService.GatewayException e) {
            return rejection(GATEWAY_UNAVAILABLE_CODE, e.getMessage());
        }

        PayForceStripeAdapter.SessionResult session =
            PayForceStripeAdapter.retrieveCheckoutSession(gateway.Named_Credential_API_Name__c, sessionId);

        if (!session.success) {
            return rejection(LINK_REJECTED_CODE,
                String.isBlank(session.errorMessage) ? INVALID_LINK_MESSAGE : session.errorMessage);
        }
        if (!linkToken.equals(session.clientReference)) {
            // The session is real but belongs to a different payment request.
            return rejection(LINK_REJECTED_CODE, INVALID_LINK_MESSAGE);
        }

        PayForceGatewayService.AuthResult result = new PayForceGatewayService.AuthResult();
        result.success = true;
        result.transactionToken = session.paymentIntentId;
        result.responseCode = session.paymentStatus;

        Decimal amount = (link.Payment_Request__r == null) ? null : link.Payment_Request__r.Amount__c;

        /*
         * WHICH INSTALMENTS THIS PAYMENT SETTLED
         *
         * The selection travels back on the return URL, which means the payer could edit it - so
         * it is checked against the money Stripe says it actually took, not taken on trust.
         * amountForInstalments has already refused anything not owed; if what remains does not
         * match the charge, the payment is still recorded (it happened) but no instalment is
         * marked settled, because the honest answer to "which ones did this pay" is then unknown.
         *
         * amount_total is in the currency's smallest unit, which is what Stripe returns and what
         * the adapter passes through untouched.
         */
        List<Integer> claimed = parseInstalments(instalments);
        Decimal selected = amountForInstalments(link, claimed);
        List<Integer> settled = null;
        if (selected != null) {
            amount = selected;
            Decimal charged = (session.amountTotal == null)
                ? null
                : (session.amountTotal / 100).setScale(2, System.RoundingMode.HALF_UP);
            if (charged == null || charged == selected) {
                settled = claimed;
            } else {
                amount = charged;
                System.debug(
                    LoggingLevel.ERROR,
                    'PayForceCheckoutController.confirmCheckout: instalments claimed ' + instalments +
                        ' are worth ' + selected + ' but Stripe charged ' + charged +
                        ' - the payment is recorded and no instalment is marked settled.'
                );
            }
        }

        PayForceAutoCapture.attempt(gateway, result);
        persistOutcome(link, gateway, amount, resolveCurrencyCode(link), result, settled);
        return result;
    }

    // ------------------------------------------------------------------ on-page payment

    /**
     * Mints what the page needs to collect a card IN OUR OWN LAYOUT rather than at Stripe's.
     *
     * Identical to PayForceCheckoutControllerGuest.preparePayment in everything but the audience it
     * serves, because the two checkouts are meant to be the same page. Returns the merchant's
     * publishable key and a client secret for a fresh manual-capture PaymentIntent; Stripe Elements
     * mounts against those inside our own card, and the payer's card number goes straight from their
     * browser to Stripe without passing through Apex.
     *
     * NOT cacheable, deliberately. A client secret authorises confirming one specific payment, and
     * caching one would hand a later visitor the previous payer's intent.
     */
    @AuraEnabled
    public static PayForceStripeAdapter.IntentResult preparePayment(String linkToken, String instalments) {
        // Every caller before Auto Pay EMI existed. Unchanged behaviour.
        return preparePaymentCore(linkToken, instalments, false);
    }

    /**
     * As preparePayment above, for a payer who may ask to save the card for future instalments.
     *
     * A separate method rather than an overload of preparePayment - Salesforce refuses to deploy
     * two @AuraEnabled methods of the same name, so the original stays untouched and callers who
     * do not know about Auto Pay EMI keep calling exactly what they always called.
     *
     * @param autoPayEmi true when the payer has ticked "Automatically pay my remaining EMI
     *        instalments" for the payment they are about to make. Only changes anything when the
     *        request actually has an EMI plan - it is silently ignored otherwise, the same as a
     *        non-EMI link ignores an instalment selection today.
     */
    @AuraEnabled
    public static PayForceStripeAdapter.IntentResult preparePaymentWithAutoPay(
        String linkToken, String instalments, Boolean autoPayEmi
    ) {
        return preparePaymentCore(linkToken, instalments, autoPayEmi);
    }

    private static PayForceStripeAdapter.IntentResult preparePaymentCore(
        String linkToken, String instalments, Boolean autoPayEmi
    ) {
        PayForceStripeAdapter.IntentResult rejected = new PayForceStripeAdapter.IntentResult();

        if (String.isBlank(linkToken)) {
            rejected.errorMessage = INVALID_LINK_MESSAGE;
            return rejected;
        }
        Payment_Link__c link = findLinkByToken(linkToken);
        if (link == null) {
            rejected.errorMessage = INVALID_LINK_MESSAGE;
            return rejected;
        }
        String linkRejection = invalidReasonFor(link);
        if (linkRejection != null) {
            rejected.errorMessage = linkRejection;
            return rejected;
        }

        Decimal amount = (link.Payment_Request__r == null) ? null : link.Payment_Request__r.Amount__c;
        Decimal selected = amountForInstalments(link, parseInstalments(instalments));
        if (selected != null) {
            amount = selected;
        }
        if (amount == null || amount <= 0) {
            rejected.errorMessage = 'This link has no amount to charge.';
            return rejected;
        }

        Gateway_Connection__c gateway;
        try {
            gateway = PayForceGatewayService.resolveActiveGateway(resolveMerchantId(link));
        } catch (PayForceGatewayService.GatewayException e) {
            rejected.errorMessage = e.getMessage();
            return rejected;
        }
        if (String.isBlank(gateway.Publishable_Key__c)) {
            // A setup gap an admin can close, and not a secret: it says a PUBLIC key is missing.
            rejected.errorMessage =
                'This merchant has no publishable key configured, so the payment form cannot be shown.';
            return rejected;
        }

        /*
         * The idempotency key is scoped to the link AND the instalment selection, not the link
         * alone. PayForceStripeAdapter.createPaymentIntent folds amount into the key too, and an
         * EMI plan's instalments are routinely the same amount as each other, so scoping by
         * link+amount made paying instalment 2 look, to Stripe, like a retried request for the
         * intent already created (and already confirmed) for instalment 1. Stripe correctly
         * returned that same old intent rather than minting a new one, and confirming an
         * already-confirmed intent against a fresh card is exactly what produces a bare "A
         * processing error occurred" with nothing recorded on our side - the failure happens in
         * the browser, against Stripe, before Apex is ever called again. An ordinary
         * (non-instalment) link has nothing to disambiguate and keeps the link-only scope,
         * unchanged from before.
         */
        String idempotencyScope = String.isBlank(instalments) ? linkToken : (linkToken + ':' + instalments);

        /*
         * Only an EMI plan has a "next instalment" for PayForceEmiCalculator to auto-charge; ticking
         * the box on an ordinary link would ask Stripe to save a card nothing will ever reuse.
         */
        Boolean isEmiPlan = link.Payment_Request__r != null
            && link.Payment_Request__r.EMI_Months__c != null && link.Payment_Request__r.EMI_Months__c > 0;
        if (autoPayEmi == true && isEmiPlan) {
            return PayForceStripeAdapter.createPaymentIntent(
                gateway.Named_Credential_API_Name__c, amount, resolveCurrencyCode(link),
                describeFor(link), linkToken, gateway.Publishable_Key__c, idempotencyScope,
                true, link.Payment_Request__r.Stripe_Customer_Id__c, UserInfo.getUserEmail()
            );
        }
        return PayForceStripeAdapter.createPaymentIntent(
            gateway.Named_Credential_API_Name__c, amount, resolveCurrencyCode(link),
            describeFor(link), linkToken, gateway.Publishable_Key__c, idempotencyScope
        );
    }

    /**
     * Mints what the page needs to collect a US bank account (ACH Direct Debit) IN OUR OWN LAYOUT,
     * exactly as preparePayment does for a card - see that method's header for the shared reasoning
     * on why the page can look like ours while everything Stripe collects stays on Stripe's origin.
     *
     * A separate method rather than a parameter on preparePayment - Salesforce refuses two
     * @AuraEnabled methods of the same name, the same reason preparePaymentWithAutoPay is separate.
     * This is only ever called after the payer has already picked the "ACH" chip on the checkout
     * page, so there is nothing for the two methods to compete over.
     */
    @AuraEnabled
    public static PayForceStripeAdapter.IntentResult prepareBankPayment(String linkToken, String instalments) {
        PayForceStripeAdapter.IntentResult rejected = new PayForceStripeAdapter.IntentResult();

        if (String.isBlank(linkToken)) {
            rejected.errorMessage = INVALID_LINK_MESSAGE;
            return rejected;
        }
        Payment_Link__c link = findLinkByToken(linkToken);
        if (link == null) {
            rejected.errorMessage = INVALID_LINK_MESSAGE;
            return rejected;
        }
        String linkRejection = invalidReasonFor(link);
        if (linkRejection != null) {
            rejected.errorMessage = linkRejection;
            return rejected;
        }

        Decimal amount = (link.Payment_Request__r == null) ? null : link.Payment_Request__r.Amount__c;
        Decimal selected = amountForInstalments(link, parseInstalments(instalments));
        if (selected != null) {
            amount = selected;
        }
        if (amount == null || amount <= 0) {
            rejected.errorMessage = 'This link has no amount to charge.';
            return rejected;
        }

        Gateway_Connection__c gateway;
        try {
            gateway = PayForceGatewayService.resolveActiveGateway(resolveMerchantId(link));
        } catch (PayForceGatewayService.GatewayException e) {
            rejected.errorMessage = e.getMessage();
            return rejected;
        }
        if (String.isBlank(gateway.Publishable_Key__c)) {
            rejected.errorMessage =
                'This merchant has no publishable key configured, so the payment form cannot be shown.';
            return rejected;
        }

        // Same rule as preparePaymentCore's idempotencyScope - see its own comment on why.
        String idempotencyScope = String.isBlank(instalments) ? linkToken : (linkToken + ':' + instalments);
        return PayForceStripeAdapter.createBankPaymentIntent(
            gateway.Named_Credential_API_Name__c, amount, resolveCurrencyCode(link),
            describeFor(link), linkToken, gateway.Publishable_Key__c, idempotencyScope
        );
    }

    /**
     * Mints what the page needs to collect a UPI payment IN OUR OWN LAYOUT - the UPI sibling of
     * prepareBankPayment above, same reasoning throughout.
     *
     * UPI only ever settles in rupees, so this refuses a link whose own currency is not INR even if
     * the payer somehow reaches this call (the UPI chip is already hidden client-side for any other
     * currency - see enabledMethodsFor) - the same defence-in-depth posture the rest of this
     * controller takes wherever a chip's absence is also enforced server-side.
     */
    @AuraEnabled
    public static PayForceStripeAdapter.IntentResult prepareUpiPayment(String linkToken, String instalments) {
        PayForceStripeAdapter.IntentResult rejected = new PayForceStripeAdapter.IntentResult();

        if (String.isBlank(linkToken)) {
            rejected.errorMessage = INVALID_LINK_MESSAGE;
            return rejected;
        }
        Payment_Link__c link = findLinkByToken(linkToken);
        if (link == null) {
            rejected.errorMessage = INVALID_LINK_MESSAGE;
            return rejected;
        }
        String linkRejection = invalidReasonFor(link);
        if (linkRejection != null) {
            rejected.errorMessage = linkRejection;
            return rejected;
        }
        String currencyCode = resolveCurrencyCode(link);
        if (!'INR'.equalsIgnoreCase(currencyCode)) {
            rejected.errorMessage = 'UPI is only available for payments in INR.';
            return rejected;
        }

        Decimal amount = (link.Payment_Request__r == null) ? null : link.Payment_Request__r.Amount__c;
        Decimal selected = amountForInstalments(link, parseInstalments(instalments));
        if (selected != null) {
            amount = selected;
        }
        if (amount == null || amount <= 0) {
            rejected.errorMessage = 'This link has no amount to charge.';
            return rejected;
        }

        Gateway_Connection__c gateway;
        try {
            gateway = PayForceGatewayService.resolveActiveGateway(resolveMerchantId(link));
        } catch (PayForceGatewayService.GatewayException e) {
            rejected.errorMessage = e.getMessage();
            return rejected;
        }
        if (String.isBlank(gateway.Publishable_Key__c)) {
            rejected.errorMessage =
                'This merchant has no publishable key configured, so the payment form cannot be shown.';
            return rejected;
        }

        String idempotencyScope = String.isBlank(instalments) ? linkToken : (linkToken + ':' + instalments);
        return PayForceStripeAdapter.createUpiPaymentIntent(
            gateway.Named_Credential_API_Name__c, amount, currencyCode,
            describeFor(link), linkToken, gateway.Publishable_Key__c, idempotencyScope
        );
    }

    /**
     * Records a payment the PAGE says it confirmed, after asking Stripe what actually happened.
     *
     * The page is not trusted with the outcome: an intent that is not authorised, or whose metadata
     * names a different link, is refused and nothing is written.
     */
    @AuraEnabled
    public static PayForceGatewayService.AuthResult confirmPayment(
        String linkToken, String intentId, String instalments, String payerName, String methodType
    ) {
        // Every caller before Auto Pay EMI existed. Unchanged behaviour.
        return confirmPaymentSafely(linkToken, intentId, instalments, payerName, methodType, false);
    }

    /**
     * As confirmPayment above, for a payer who may have asked to save the card for future
     * instalments.
     *
     * A separate method rather than an overload of confirmPayment - Salesforce refuses to deploy
     * two @AuraEnabled methods of the same name, so the original stays untouched and callers who
     * do not know about Auto Pay EMI keep calling exactly what they always called.
     *
     * @param autoPayEmi true when the payer ticked "Automatically pay my remaining EMI instalments"
     *        on this checkout. Only ever has an effect when this payment settles at least one EMI
     *        instalment and leaves at least one more unpaid - see enableAutoPayEmiIfRequested.
     */
    @AuraEnabled
    public static PayForceGatewayService.AuthResult confirmPaymentWithAutoPay(
        String linkToken, String intentId, String instalments, String payerName, String methodType,
        Boolean autoPayEmi
    ) {
        return confirmPaymentSafely(linkToken, intentId, instalments, payerName, methodType, autoPayEmi);
    }

    /*
     * NOTHING IN HERE MAY THROW.
     *
     * By the time this runs the gateway has already authorised the card - the money is held. An
     * exception escaping to the LWC becomes "A processing error occurred", which tells the payer
     * nothing, tells us nothing, and leaves an authorisation at the gateway with no record of it in
     * Salesforce. That happened: an intent reached requires_capture while this method threw and
     * wrote nothing.
     *
     * Every failure is caught below and reported as a failed AuthResult carrying its own reason, so
     * the page can say something true and the cause is in the debug log rather than lost.
     *
     * payerName is the Customer or Name on Card field the payer typed - never validated, never
     * shown back to anyone but an internal operator on the transaction list, and blank is a
     * completely ordinary value: nothing requires a payer to type a name at all.
     *
     * methodType is which chip - Credit Card, Debit Card, ACH, Apple Pay - was selected when they
     * paid. Every field collected here is a card regardless of the chip (this flow only ever mounts
     * Stripe's card Elements), so this is a display label the payer chose, not an instruction about
     * how to process the charge - resolveMethodType inside persistOutcome checks it against the
     * picklist's own values before it is ever written.
     */
    private static PayForceGatewayService.AuthResult confirmPaymentSafely(
        String linkToken, String intentId, String instalments, String payerName, String methodType,
        Boolean autoPayEmi
    ) {
        try {
            return confirmPaymentInner(linkToken, intentId, instalments, payerName, methodType, autoPayEmi);
        } catch (Exception e) {
            System.debug(
                LoggingLevel.ERROR,
                'PayForceCheckoutController.confirmPayment failed AFTER the gateway authorised intent ' + intentId +
                    ' - ' + e.getTypeName() + ': ' + e.getMessage() + ' at ' + e.getStackTraceString()
            );
            return rejection(
                LINK_REJECTED_CODE,
                'The payment was authorised but could not be recorded. Please contact the merchant ' +
                    'with reference ' + intentId + ' rather than paying again.'
            );
        }
    }

    /** The body of confirmPayment. Separated so the wrapper above can catch everything it raises. */
    private static PayForceGatewayService.AuthResult confirmPaymentInner(
        String linkToken, String intentId, String instalments, String payerName, String methodType,
        Boolean autoPayEmi
    ) {
        if (String.isBlank(linkToken) || String.isBlank(intentId)) {
            return rejection(LINK_REJECTED_CODE, INVALID_LINK_MESSAGE);
        }
        Payment_Link__c link = findLinkByToken(linkToken);
        if (link == null) {
            return rejection(LINK_REJECTED_CODE, INVALID_LINK_MESSAGE);
        }

        Gateway_Connection__c gateway;
        try {
            gateway = PayForceGatewayService.resolveActiveGateway(resolveMerchantId(link));
        } catch (PayForceGatewayService.GatewayException e) {
            return rejection(GATEWAY_UNAVAILABLE_CODE, e.getMessage());
        }

        PayForceStripeAdapter.IntentResult intent =
            PayForceStripeAdapter.retrievePaymentIntent(gateway.Named_Credential_API_Name__c, intentId);

        if (!intent.success) {
            /*
             * ACH microdeposit verification, and the one shape of "not yet successful" this method
             * does not reject outright - see pendingVerification's own header. Every other case
             * below it is a genuine failure: a declined method, an expired intent, or (with a
             * mismatched linkReference) somebody replaying an id that is not theirs.
             */
            if ('requires_action'.equals(intent.status) && 'verify_with_microdeposits'.equals(intent.nextActionType)
                    && linkToken.equals(intent.linkReference) && String.isNotBlank(intent.hostedVerificationUrl)) {
                return pendingVerification(link, gateway, intent, payerName, methodType);
            }
            return rejection(LINK_REJECTED_CODE,
                String.isBlank(intent.errorMessage) ? INVALID_LINK_MESSAGE : intent.errorMessage);
        }
        if (!linkToken.equals(intent.linkReference)) {
            // A real intent, but raised for a different payment. Somebody replaying an id.
            return rejection(LINK_REJECTED_CODE, INVALID_LINK_MESSAGE);
        }

        PayForceGatewayService.AuthResult result = new PayForceGatewayService.AuthResult();
        result.success = true;
        result.transactionToken = intent.intentId;
        result.responseCode = intent.status;

        Decimal amount = (link.Payment_Request__r == null) ? null : link.Payment_Request__r.Amount__c;

        /*
         * Reconciled against the money Stripe says it took rather than the page's word. If the claim
         * and the charge disagree the payment is still recorded, because it happened, but nothing is
         * marked settled - the honest answer to "which ones did this pay" is then unknown.
         */
        List<Integer> claimed = parseInstalments(instalments);
        Decimal selected = amountForInstalments(link, claimed);
        List<Integer> settled = null;
        if (selected != null) {
            amount = selected;
            Decimal charged = (intent.amount == null)
                ? null
                : (intent.amount / 100).setScale(2, System.RoundingMode.HALF_UP);
            if (charged == null || charged == selected) {
                settled = claimed;
            } else {
                amount = charged;
                System.debug(
                    LoggingLevel.ERROR,
                    'PayForceCheckoutController.confirmPayment: instalments claimed ' + instalments +
                        ' are worth ' + selected + ' but Stripe charged ' + charged +
                        ' - the payment is recorded and no instalment is marked settled.'
                );
            }
        }

        PayForceAutoCapture.attempt(gateway, result);
        persistOutcome(link, gateway, amount, resolveCurrencyCode(link), result, settled, payerName, methodType);
        if (autoPayEmi == true) {
            // Best-effort, same as the settlement call above: an opt-in enhancement must never put
            // the payment itself at risk. See the method header for what it actually checks.
            try {
                enableAutoPayEmiIfRequested(link, intent, settled);
            } catch (Exception e) {
                System.debug(
                    LoggingLevel.ERROR,
                    'Could not turn on Auto Pay EMI for request ' + link.Payment_Request__c +
                        ' - ' + e.getTypeName() + ': ' + e.getMessage()
                );
            }
        }
        return result;
    }

    /**
     * The ACH microdeposit-verification case: Stripe has accepted the bank account but the payer
     * must confirm ownership of it before anything can be captured - see
     * PayForceStripeAdapter.createBankPaymentIntent's header on verification_method for why this is
     * the ordinary path for this method, not an edge case.
     *
     * Records a Payment__c in Pending, unlike every other outcome persistOutcome writes: nothing has
     * been authorised or held, so Authorized would be a lie, and nothing was declined, so Failed
     * would be too. The link is deliberately NOT spent here and the request is NOT marked Paid -
     * there is nothing yet to be sure happened, and a payer who never finishes verification must not
     * have spent their link on nothing. PayForceWebhookEventHandler settles it, the one time
     * settlement does not happen synchronously at checkout, once payment_intent.succeeded actually
     * arrives days later and finds this row by its Gateway_Transaction_Token__c.
     *
     * IDEMPOTENT ON Gateway_Transaction_Token__c
     *   A payer can reach this method more than once for the SAME intent - a second "Pay securely"
     *   press while it still sits at requires_action, a page the payer never left after entering the
     *   verification code the first time, confirmUsBankAccountPayment's own client-side retry after
     *   the 15-second timeout race. Without this check each call inserted a fresh Payment__c, leaving
     *   several rows for one real payment attempt, most of them abandoned. An existing Pending row
     *   for this exact intent and link is updated in place instead of duplicated; once a row has
     *   moved past Pending (the webhook already resolved it, Captured or Failed) it is left alone -
     *   the payer's browser calling back in late must never overwrite an outcome Stripe already
     *   reported.
     */
    private static PayForceGatewayService.AuthResult pendingVerification(
        Payment_Link__c link, Gateway_Connection__c gateway, PayForceStripeAdapter.IntentResult intent,
        String payerName, String methodType
    ) {
        PayForceGatewayService.AuthResult result = new PayForceGatewayService.AuthResult();
        result.success = true;
        result.transactionToken = intent.intentId;
        result.responseCode = intent.status;
        result.redirectUrl = intent.hostedVerificationUrl;

        String token = truncate(intent.intentId, TRANSACTION_TOKEN_MAX_LENGTH);
        Payment__c payment;
        List<Payment__c> existing = [
            SELECT Id, Status__c
            FROM Payment__c
            WHERE Gateway_Transaction_Token__c = :token AND Payment_Link__c = :link.Id
            LIMIT 1
        ];
        if (!existing.isEmpty()) {
            if (!PAYMENT_STATUS_PENDING.equals(existing[0].Status__c)) {
                // Already resolved by the webhook - report that outcome's id, touch nothing.
                result.paymentId = existing[0].Id;
                return result;
            }
            payment = new Payment__c(Id = existing[0].Id);
        } else {
            payment = new Payment__c(
                Payment_Link__c = link.Id,
                Gateway_Transaction_Token__c = token
            );
        }
        payment.Status__c = PAYMENT_STATUS_PENDING;
        payment.Capture_Type__c = CAPTURE_TYPE_AUTO;
        payment.Amount__c = (intent.amount == null) ? null : (intent.amount / 100).setScale(2, System.RoundingMode.HALF_UP);
        payment.Merchant__c = resolveMerchantId(link);
        payment.Gateway_Connection__c = (gateway == null) ? null : gateway.Id;
        payment.Initiation_Channel__c = INITIATION_CHANNEL_PAYMENT_LINK;
        payment.Payment_Method_Type__c = resolveMethodType(methodType);
        payment.Processed_Date__c = System.now();
        payment.Payment_Type__c = PAYMENT_TYPE_GENERATE_LINK;
        // Stripe reports currency in lower case; the picklist's own values (and isSupportedPaymentCurrency's
        // check against them) are upper case - same normalisation resolveCurrencyCode does elsewhere.
        String currencyCode = String.isBlank(intent.currencyCode) ? null : intent.currencyCode.trim().toUpperCase();
        if (isSupportedPaymentCurrency(currencyCode)) {
            payment.Currency__c = currencyCode;
        }
        String normalizedPayerName = String.isBlank(payerName) ? null : payerName.trim();
        if (normalizedPayerName != null) {
            payment.Payer_Name__c = truncate(normalizedPayerName, PAYER_NAME_MAX_LENGTH);
        }
        if (link.Payment_Request__r != null) {
            payment.Related_Record_Id__c = link.Payment_Request__r.Related_Record_Id__c;
        }

        try {
            upsert payment;
            result.paymentId = payment.Id;
        } catch (Exception e) {
            System.debug(
                LoggingLevel.ERROR,
                'Could not record pending ACH verification for link ' + link.Id + ' - ' +
                    e.getTypeName() + ': ' + e.getMessage()
            );
        }
        return result;
    }

    /**
     * Saves the card this payment just confirmed so PayForceEmiAutoChargeBatch can charge the rest
     * of the plan on its own, one month at a time.
     *
     * Silently does nothing - not an error - when there is no card to save (intent.paymentMethodId
     * blank, e.g. a wallet Stripe did not attach one for), no EMI plan on this request, this payment
     * did not actually settle an instalment (settled null/empty - an amount mismatch, or an ordinary
     * non-EMI payment), or the plan the payer just paid was already the last instalment - there is
     * nothing left to auto-charge.
     */
    private static void enableAutoPayEmiIfRequested(
        Payment_Link__c link, PayForceStripeAdapter.IntentResult intent, List<Integer> settled
    ) {
        if (String.isBlank(intent.paymentMethodId) || settled == null || settled.isEmpty()
                || link.Payment_Request__r == null || link.Payment_Request__r.EMI_Months__c == null
                || link.Payment_Request__r.EMI_Months__c <= 0) {
            return;
        }
        Payment_Request__c request = link.Payment_Request__r;
        Set<Integer> paidBefore = PayForceEmiCalculator.parsePaid(request.EMI_Instalments_Paid__c);
        Set<Integer> paidAfter = new Set<Integer>(paidBefore);
        paidAfter.addAll(settled);
        if (paidAfter.size() >= Integer.valueOf(request.EMI_Months__c)) {
            // This payment finished the plan - nothing left for auto-pay to do.
            return;
        }

        Database.update(
            new Payment_Request__c(
                Id = link.Payment_Request__c,
                Auto_Pay_EMI__c = true,
                Stripe_Customer_Id__c = truncate(intent.customerId, STRIPE_ID_MAX_LENGTH),
                Stripe_Payment_Method_Id__c = truncate(intent.paymentMethodId, STRIPE_ID_MAX_LENGTH),
                Next_Auto_Charge_Date__c = Date.today().addMonths(1),
                Auto_Charge_Error__c = null
            ),
            AccessLevel.USER_MODE
        );
    }

    /**
     * The merchant's enabled payment methods, in the order the merchant arranged them.
     *
     * Read from the same Payment_Method__c rows the Config Hub preview reads, so neither side can
     * show a method the other does not.
     *
     * UPI is filtered out here regardless of the merchant's own toggle unless this link's own
     * currency is INR - UPI only ever settles in rupees, and a merchant who enabled it while mostly
     * charging in USD would otherwise see it offered on every link, not just the ones it can work on.
     */
    private static List<String> enabledMethodsFor(Id merchantId, String currencyCode) {
        List<String> out = new List<String>();
        if (merchantId == null) {
            return out;
        }
        Boolean upiEligible = 'INR'.equalsIgnoreCase(currencyCode);
        for (Payment_Method__c method : [
            SELECT Method_Type__c
            FROM Payment_Method__c
            WHERE Merchant__c = :merchantId AND Is_Enabled__c = TRUE AND Method_Type__c != NULL
            ORDER BY Display_Order__c ASC NULLS LAST, Method_Type__c ASC
            LIMIT 20
        ]) {
            if ('UPI'.equalsIgnoreCase(method.Method_Type__c) && !upiEligible) {
                continue;
            }
            out.add(method.Method_Type__c);
        }
        return out;
    }

    /** What the payer sees as the line item on the Stripe page. */
    private static String describeFor(Payment_Link__c link) {
        String merchant = (link.Merchant__r == null) ? null : link.Merchant__r.Name;
        String reference = (link.Payment_Request__r == null) ? null : link.Payment_Request__r.Name;
        if (String.isNotBlank(merchant) && String.isNotBlank(reference)) {
            return merchant + ' - ' + reference;
        }
        return String.isNotBlank(merchant) ? merchant : 'Payment';
    }

    // ------------------------------------------------------------------ persistence

    /**
     * Writes the outcome of one authorisation attempt. Called only after the callout has returned,
     * so no DML is pending when the request goes out.
     *
     * A persistence failure never rewrites the answer given to the caller: the gateway has already
     * moved money, and reporting a failure here would invite a double charge on retry. The failure
     * is logged instead.
     */
    private static void persistOutcome(
        Payment_Link__c link,
        Gateway_Connection__c gateway,
        Decimal amount,
        String currencyCode,
        PayForceGatewayService.AuthResult result
    ) {
        // authorizePayment's raw payment-method-token flow never collects a name or a chip of its own.
        persistOutcome(link, gateway, amount, currencyCode, result, null, null, null);
    }

    /**
     * @param settledInstalments instalment numbers this payment covers, or null when the payment
     *        is not part of an instalment plan - in which case the request moves to Paid on the
     *        first successful payment, exactly as it always has.
     */
    private static void persistOutcome(
        Payment_Link__c link,
        Gateway_Connection__c gateway,
        Decimal amount,
        String currencyCode,
        PayForceGatewayService.AuthResult result,
        List<Integer> settledInstalments
    ) {
        /*
         * The hosted Stripe Checkout page (confirmCheckout) collects both the payer's name and the
         * method chip on Stripe's own domain, not ours - this call site has neither to give, so both
         * fall back to their defaults (no name; Credit Card).
         */
        persistOutcome(link, gateway, amount, currencyCode, result, settledInstalments, null, null);
    }

    /**
     * @param payerName the Customer or Name on Card field the payer typed at checkout, or null when
     *        the caller has no name to offer - authorizePayment's raw token flow, the hosted-checkout
     *        flow, or a payer who left both fields blank. Never validated beyond a length truncation:
     *        it is a display label for an internal operator, not an instruction, and is not sent to
     *        the gateway from here.
     * @param methodType the chip the payer had selected - Credit Card, Debit Card, ACH, Apple Pay -
     *        or null when the caller has none to offer. Checked against the picklist's own values by
     *        resolveMethodType before it is written; a caller with nothing usable gets Credit Card.
     */
    private static void persistOutcome(
        Payment_Link__c link,
        Gateway_Connection__c gateway,
        Decimal amount,
        String currencyCode,
        PayForceGatewayService.AuthResult result,
        List<Integer> settledInstalments,
        String payerName,
        String methodType
    ) {
        Boolean authorized = (result != null && result.success == true);
        /*
         * Capture is automatic, so a confirmed payment normally comes back succeeded: the money is
         * already taken and there is nothing left to capture. responseCode carries Stripe's own
         * status. Anything else that succeeded - requires_capture from an intent raised before the
         * switch, or a gateway that only holds - is still recorded as Authorized, and the webhook
         * moves it to Captured when Stripe says so.
         */
        Boolean captured = authorized && GATEWAY_STATUS_TAKEN.contains(result.responseCode);

        Payment__c payment = new Payment__c(
            Status__c = captured ? PAYMENT_STATUS_CAPTURED
                : (authorized ? PAYMENT_STATUS_AUTHORIZED : PAYMENT_STATUS_FAILED),
            Capture_Type__c = captured ? CAPTURE_TYPE_AUTO : CAPTURE_TYPE_MANUAL,
            Amount__c = amount,
            Merchant__c = resolveMerchantId(link),
            Gateway_Connection__c = (gateway == null) ? null : gateway.Id,
            Initiation_Channel__c = INITIATION_CHANNEL_PAYMENT_LINK,
            Payment_Method_Type__c = resolveMethodType(methodType),
            Processed_Date__c = System.now(),
            Payment_Type__c = PAYMENT_TYPE_GENERATE_LINK,
            /*
             * Unconditional, and for every outcome including a failed one. This is the one field
             * that finally makes a payment reachable from its link: Payment_Request__c.Payment__c
             * only ever names the LAST payment to settle a request, so it is useless for an earlier
             * instalment or a decline. The transaction list reads Payment_Link__r.CreatedBy.Name for
             * "who generated this link" and Payment_Link__r.Payer_Account__r.Name as its fallback
             * payer display - neither is reachable without this.
             */
            Payment_Link__c = link.Id
        );
        if (isSupportedPaymentCurrency(currencyCode)) {
            payment.Currency__c = currencyCode;
        }
        String normalizedPayerName = String.isBlank(payerName) ? null : payerName.trim();
        if (normalizedPayerName != null) {
            payment.Payer_Name__c = truncate(normalizedPayerName, PAYER_NAME_MAX_LENGTH);
        }
        /*
         * The record the link was raised from, carried down from the request onto the payment.
         *
         * Payment_Request__c has always recorded it; Payment__c did not, which meant a record page
         * could raise a link, get paid, and still have nothing to show for it - the payment existed
         * but pointed at no record. findLinkByToken already selects the field, so this costs
         * nothing beyond the assignment.
         */
        if (link.Payment_Request__r != null) {
            payment.Related_Record_Id__c = link.Payment_Request__r.Related_Record_Id__c;
            /*
             * The snapshot is deliberately NOT copied onto the payment here.
             *
             * This runs as the payer, and pointing a lookup at a record costs record access to it,
             * not merely permission to see the field - Salesforce refuses the whole insert with
             * INSUFFICIENT_ACCESS_ON_CROSS_REFERENCE_ENTITY. Granting that access would mean
             * opening Source_Record__c to external users, and every snapshot carries the name and
             * amount of the record it was taken from, so one payer would be able to read every
             * other customer's. A payment is not worth that.
             *
             * Nothing is lost. Payment_Request__c.Related_Record__c still holds the snapshot,
             * written by generateLink where the internal user could see the record, and the
             * transactions table falls back to Related_Record_Id__c for the payment itself.
             */
        }
        if (authorized) {
            payment.Gateway_Transaction_Token__c = truncate(result.transactionToken, TRANSACTION_TOKEN_MAX_LENGTH);
            /*
             * Authorized rather than Captured means PayForceAutoCapture tried and could not - the
             * card is still fine, only the automatic step failed. Recorded here rather than
             * swallowed, so the transaction console shows an operator why this one needs the
             * Capture button instead of leaving them to guess.
             */
            if (result != null && String.isNotBlank(result.autoCaptureError)) {
                payment.Gateway_Response_Code__c = truncate('AUTO_CAPTURE_FAILED', RESPONSE_CODE_MAX_LENGTH);
                payment.Gateway_Error_Message__c = truncate(result.autoCaptureError, ERROR_MESSAGE_MAX_LENGTH);
            }
        } else {
            String failureCode = (result == null) ? null : result.responseCode;
            String failureMessage = (result == null) ? null : result.errorMessage;
            payment.Gateway_Response_Code__c = truncate(failureCode, RESPONSE_CODE_MAX_LENGTH);
            payment.Gateway_Error_Message__c = truncate(failureMessage, ERROR_MESSAGE_MAX_LENGTH);
        }

        /*
         * The insert stands on its own, and the bookkeeping after it is allowed to fail.
         *
         * WHY THESE ARE TWO TRY BLOCKS AND NOT ONE
         *   They were one, and the catch named DmlException. A Guest User has no Edit on
         *   Payment_Link__c - the platform refuses to grant it - so the use-count update threw
         *   System.NoAccessException, which that catch did not name. Uncaught, it rolled the whole
         *   transaction back, INCLUDING the payment that had just been inserted. Stripe had taken
         *   the authorisation and Salesforce recorded nothing at all: the one outcome a payment
         *   system must never produce.
         *
         *   So the payment is committed first, and everything after it catches Exception rather
         *   than DmlException. A missing permission now costs an un-incremented counter, which an
         *   admin can see and fix, instead of a payment that vanished.
         */
        try {
            insert payment;
            // Lets a caller (the checkout page, building a receipt) find this row without a second
            // query keyed on something less direct than the id DML itself just assigned.
            result.paymentId = payment.Id;
        } catch (Exception e) {
            System.debug(
                LoggingLevel.ERROR,
                'Could not record the payment for link ' + link.Id + ' - ' + e.getTypeName() + ': ' + e.getMessage()
            );
        }

        /*
         * The rest of the bookkeeping - spending the link, moving the request to Paid - is applied
         * DIRECTLY and SYNCHRONOUSLY, in this same transaction, by calling
         * PayForceSettlementHandler.handle() as a plain Apex method rather than publishing an event
         * for it to pick up later.
         *
         * NOT EventBus.publish, on purpose. That is what the Guest flow still uses, because a Guest
         * User can never be granted Edit on Payment_Link__c or Payment_Request__c - the licence
         * refuses it outright - so publishing and letting the event's subscriber trigger apply the
         * change under a different execution context is the only way a guest payment can spend its
         * own link at all.
         *
         * A Community payer is not a Guest User. PayForce_Community_User already grants Edit on
         * both objects (see that permission set's own comments), and calling the handler directly
         * here was verified to work against this exact license and profile. Publishing the event
         * instead was tried first, on the theory that one code path for both audiences was worth
         * the indirection - but a real Community checkout left Use_Count__c at 0 and the request
         * still "Sent" hours after a successful, recorded payment, while the identical update
         * applied directly (or via a manually re-published event, synchronously flushed) always
         * succeeded. Something about asynchronous platform event delivery for an authenticated
         * Experience Cloud publisher in this org does not reliably happen - published() reporting
         * isSuccess() true only means the event was queued, never that a subscriber ran it - and
         * that undiagnosed unreliability is reason enough to not depend on it for an audience that
         * has a working direct path.
         *
         * Reusing PayForceSettlementHandler.handle() rather than duplicating its rules keeps there
         * being exactly one definition of "what a settlement does" - the Guest flow's async trigger
         * and this direct call both end up running the identical method, just invoked two different
         * ways for two audiences with two different levels of access to the objects it writes to.
         *
         * handle() already catches and logs its own DML failures via Database.update(.., false)
         * rather than throwing, so a permission or validation problem here still cannot roll back
         * the payment inserted above.
         */
        if (authorized && payment.Id != null) {
            try {
                PayForceSettlementHandler.handle(new List<PayForce_Settlement__e>{
                    new PayForce_Settlement__e(
                        Payment_Link_Id__c = link.Id,
                        Payment_Id__c = payment.Id,
                        Settled_Instalments__c = (settledInstalments == null || settledInstalments.isEmpty())
                            ? null
                            : String.join(settledInstalments, ',')
                    )
                });
            } catch (Exception e) {
                System.debug(
                    LoggingLevel.ERROR,
                    'Could not settle payment link ' + link.Id + ' directly: ' +
                        e.getTypeName() + ': ' + e.getMessage() +
                        ' The payment is recorded; the link use count and request status are not.'
                );
            }
        }

        // The detail carries the opaque gateway transaction token and the response code only. The
        // payment method token never reaches the audit trail.
        PayForceAuditLogger.log(
            AUDIT_EVENT_PAYMENT_PROCESSED,
            payment.Id,
            PAYMENT_OBJECT_API_NAME,
            auditDetail(link, gateway, amount, currencyCode, result, authorized)
        );
    }

    private static String auditDetail(
        Payment_Link__c link,
        Gateway_Connection__c gateway,
        Decimal amount,
        String currencyCode,
        PayForceGatewayService.AuthResult result,
        Boolean authorized
    ) {
        String gatewayName = (gateway == null) ? 'unknown gateway' : gateway.Name;
        String base =
            (authorized ? 'Authorized ' : 'Authorisation failed for ') +
            currencyCode +
            ' ' +
            String.valueOf(amount) +
            ' on payment link ' +
            link.Name +
            ' through ' +
            gatewayName +
            '.';

        if (authorized) {
            return base + ' Gateway transaction token: ' + result.transactionToken + '.';
        }
        String failureCode = (result == null) ? null : result.responseCode;
        return base + ' Gateway response code: ' + failureCode + '.';
    }

    // ------------------------------------------------------------------ link resolution

    /**
     * One selective query on the unique, external-id Link_Token__c. Returns null when nothing matches.
     * The token is the only client-supplied value that ever reaches a filter in this class.
     */
    /**
     * Copies the quoted instalment plan onto the context, if there is one.
     *
     * Reads the stored figures rather than recomputing them - see CheckoutContext.emiMonths on why.
     * The final instalment is derived here rather than stored, because it is the only figure that
     * follows from the others: the months before it, times the monthly amount, taken off the total.
     * Interest is derived for the same reason - it is the total less the principal, and a stored
     * copy could only ever disagree with them.
     */
    private static void applyEmiPlan(CheckoutContext context, Payment_Request__c request) {
        if (request.EMI_Months__c == null || request.EMI_Months__c <= 0) {
            return;
        }
        Integer months = Integer.valueOf(request.EMI_Months__c);
        Decimal monthly = (request.EMI_Monthly_Amount__c == null) ? 0 : request.EMI_Monthly_Amount__c;
        Decimal total = (request.EMI_Total_Payable__c == null) ? 0 : request.EMI_Total_Payable__c;
        /*
         * Amount__c holds the total payable on an EMI request, so the principal comes from its own
         * field. Falling back to Amount__c covers a request raised before that field existed, where
         * Amount__c was the principal - such a link then states no interest, which is the truthful
         * answer when there is nothing to compare against rather than an invented one.
         */
        Decimal principal = (request.EMI_Principal_Amount__c != null)
            ? request.EMI_Principal_Amount__c
            : ((request.Amount__c == null) ? 0 : request.Amount__c);

        context.emiMonths = months;
        context.emiPrincipal = principal;
        context.emiMonthlyAmount = monthly;
        context.emiTotalPayable = total;
        context.emiFinalAmount = (total - (monthly * (months - 1))).setScale(2, System.RoundingMode.HALF_UP);
        context.emiTotalInterest = (total - principal).setScale(2, System.RoundingMode.HALF_UP);
        context.emiInterestRate = (request.EMI_Interest_Rate__c == null) ? 0 : request.EMI_Interest_Rate__c;
        context.emiNoCost = (request.EMI_No_Cost__c == true);

        context.emiInstalments = PayForceEmiCalculator.schedule(
            months, monthly, total, PayForceEmiCalculator.parsePaid(request.EMI_Instalments_Paid__c)
        );
        Decimal due = 0;
        for (PayForceEmiCalculator.Instalment instalment : context.emiInstalments) {
            if (instalment.paid != true) {
                due += instalment.amount;
            }
        }
        context.emiAmountDue = due.setScale(2, System.RoundingMode.HALF_UP);
    }

    /**
     * What the selected instalments come to, or null when this is not an instalment payment.
     *
     * Every number is checked against the plan and against what is already settled, so a payer who
     * edits the list in the URL cannot pay a month twice, invent a thirteenth, or pay nothing and
     * have it recorded as everything. Null - not zero - when nothing valid is left, so the caller
     * can tell "not an EMI selection" from "an EMI selection worth nothing".
     */
    private static Decimal amountForInstalments(Payment_Link__c link, List<Integer> wanted) {
        if (wanted == null || wanted.isEmpty() || link.Payment_Request__r == null) {
            return null;
        }
        Payment_Request__c request = link.Payment_Request__r;
        if (request.EMI_Months__c == null || request.EMI_Months__c <= 0) {
            return null;
        }
        Map<Integer, Decimal> owedByNumber = new Map<Integer, Decimal>();
        for (PayForceEmiCalculator.Instalment instalment : PayForceEmiCalculator.schedule(
            Integer.valueOf(request.EMI_Months__c),
            request.EMI_Monthly_Amount__c,
            request.EMI_Total_Payable__c,
            PayForceEmiCalculator.parsePaid(request.EMI_Instalments_Paid__c)
        )) {
            if (instalment.paid != true) {
                owedByNumber.put(instalment.instalmentNumber, instalment.amount);
            }
        }

        Decimal total = 0;
        Set<Integer> counted = new Set<Integer>();
        for (Integer wantedNumber : wanted) {
            if (owedByNumber.containsKey(wantedNumber) && !counted.contains(wantedNumber)) {
                total += owedByNumber.get(wantedNumber);
                counted.add(wantedNumber);
            }
        }
        return counted.isEmpty() ? null : total.setScale(2, System.RoundingMode.HALF_UP);
    }

    /** The instalment numbers in "1,3", ignoring anything that is not one. */
    private static List<Integer> parseInstalments(String selection) {
        List<Integer> out = new List<Integer>();
        if (String.isBlank(selection)) {
            return out;
        }
        for (Integer parsed : PayForceEmiCalculator.parsePaid(selection)) {
            out.add(parsed);
        }
        return out;
    }

    /** A link raised for a signed-in customer rather than an anonymous payer. */
    private static Boolean isCommunityLink(Payment_Link__c link) {
        return link != null && COMMUNITY_AUDIENCE.equalsIgnoreCase(link.Recipient_User_Type__c);
    }

    /**
     * Whether the person on the page is anonymous.
     *
     * UserType, not a null check: on an Experience site an unauthenticated visitor still runs as a
     * real, licensed Guest User record, so there is always a user and asking who it is proves
     * nothing. Guest is the type Salesforce gives that user, and it is the only reliable signal.
     */
    private static Boolean isUnauthenticated() {
        return GUEST_USER_TYPE.equalsIgnoreCase(UserInfo.getUserType());
    }

    /**
     * A signed-in Experience Cloud payer, as opposed to a Guest or a member of staff.
     *
     * The distinction matters because only this kind of user hits the record-visibility wall that
     * makes a perfectly good link come back empty. Staff querying an unknown token really have
     * given an unknown token, and should be told so rather than sent looking for a permissions
     * problem that is not there.
     */
    private static Boolean isExternalPayer() {
        String userType = UserInfo.getUserType();
        return String.isNotBlank(userType) &&
            !GUEST_USER_TYPE.equalsIgnoreCase(userType) &&
            !INTERNAL_USER_TYPE.equalsIgnoreCase(userType);
    }


    /**
     * The merchant's Experience site, as configured in the Config Hub.
     *
     * @return the site URL, or null when no site is configured - the caller must cope, because a
     *         redirect to nowhere is worse than no redirect at all.
     */
    private static String siteUrlFor(Id merchantId) {
        if (merchantId == null) {
            return null;
        }
        for (Site_Configuration__c site : [
            SELECT Site_URL__c
            FROM Site_Configuration__c
            WHERE Merchant__c = :merchantId AND Is_Active__c = TRUE AND Site_URL__c != NULL
            ORDER BY LastModifiedDate DESC
            LIMIT 1
        ]) {
            return site.Site_URL__c;
        }
        return null;
    }

    private static Payment_Link__c findLinkByToken(String linkToken) {
        // Must run before trim(): a null linkToken here throws a NullPointerException that
        // getCheckoutContext's outer try/catch swallows into a generic invalid result, which looks
        // identical to "no such link" - exactly the case when a Community payer's token failed to
        // survive the login redirect and arrives here null instead of merely blank.
        if (String.isBlank(linkToken)) {
            return null;
        }
        String token = linkToken.trim();
        // Never the token's own value: it is a bearer credential, and a debug log is not a secret
        // store. Length alone is enough to tell a truncated token from a missing one.
        System.debug(LoggingLevel.DEBUG, 'findLinkByToken: token length ' + token.length());

        List<Payment_Link__c> links = [
            SELECT
                Id,
                Name,
                Link_Token__c,
                Recipient_User_Type__c,
                Status__c,
                Expiry_Date__c,
                Max_Allowed_Uses__c,
                Use_Count__c,
                Merchant__c,
                Merchant__r.Name,
                Merchant__r.Default_Currency__c,
                Site_Configuration__c,
                Payment_Request__c,
                Payment_Request__r.Name,
                Payment_Request__r.Related_Record_Id__c,
                Payment_Request__r.Related_Record__c,
                Payment_Request__r.Amount__c,
                Payment_Request__r.Due_Date__c,
                Payment_Request__r.EMI_Months__c,
                Payment_Request__r.EMI_Principal_Amount__c,
                Payment_Request__r.EMI_Instalments_Paid__c,
                Payment_Request__r.EMI_Interest_Rate__c,
                Payment_Request__r.EMI_Monthly_Amount__c,
                Payment_Request__r.EMI_Total_Payable__c,
                Payment_Request__r.EMI_No_Cost__c,
                Payment_Request__r.Auto_Pay_EMI__c,
                Payment_Request__r.Stripe_Customer_Id__c,
                Payment_Request__r.Status__c,
                Payment_Request__r.Merchant__c,
                Payment_Request__r.Merchant__r.Name,
                Payment_Request__r.Merchant__r.Default_Currency__c
            FROM Payment_Link__c
            WHERE Link_Token__c = :token
            LIMIT 1
        ];
        
        return links.isEmpty() ? null : links[0];
    }

    /** The three post-existence validation branches, in contract order. Null means the link is good. */
    private static String invalidReasonFor(Payment_Link__c link) {
        if (link.Status__c != LINK_STATUS_ACTIVE) {
            return INACTIVE_LINK_MESSAGE;
        }
        if (link.Expiry_Date__c != null && link.Expiry_Date__c < System.now()) {
            return EXPIRED_LINK_MESSAGE;
        }
        if (link.Max_Allowed_Uses__c != null) {
            Decimal used = (link.Use_Count__c == null) ? 0 : link.Use_Count__c;
            if (used >= link.Max_Allowed_Uses__c) {
                return USED_LINK_MESSAGE;
            }
        }
        return null;
    }

    /**
     * Payment_Link__c.Merchant__c is a denormalised convenience lookup and is not guaranteed to be
     * populated - a link raised from a Payment_Request__c carries the merchant on the request. Resolve
     * through the link first, then the request, so a link with an empty lookup still finds its gateway,
     * its currency and its branding instead of silently falling back to the platform defaults.
     */
    private static Id resolveMerchantId(Payment_Link__c link) {
        if (link == null) {
            return null;
        }
        if (link.Merchant__c != null) {
            return link.Merchant__c;
        }
        return (link.Payment_Request__r == null) ? null : link.Payment_Request__r.Merchant__c;
    }

    private static Merchant__c resolveMerchant(Payment_Link__c link) {
        if (link == null) {
            return null;
        }
        if (link.Merchant__r != null) {
            return link.Merchant__r;
        }
        return (link.Payment_Request__r == null) ? null : link.Payment_Request__r.Merchant__r;
    }

    private static String resolveCurrencyCode(Payment_Link__c link) {
        Merchant__c merchant = resolveMerchant(link);
        String merchantCurrency = (merchant == null) ? null : merchant.Default_Currency__c;
        return String.isBlank(merchantCurrency) ? DEFAULT_CURRENCY_CODE : merchantCurrency.trim().toUpperCase();
    }

    /** The request's auto number is the customer-visible reference; the link's own is the fallback. */
    private static String resolveInvoiceReference(Payment_Link__c link) {
        if (link.Payment_Request__r != null && String.isNotBlank(link.Payment_Request__r.Name)) {
            return link.Payment_Request__r.Name;
        }
        return link.Name;
    }

    // ------------------------------------------------------------------ branding

    /**
     * The merchant's active Site_Configuration__c, or null when the merchant has none.
     *
     * One query, no loop over queries. When the link names a configuration of its own and that
     * record is one of the merchant's active ones, it wins; otherwise the most recently maintained
     * active configuration is used, so the result is deterministic either way.
     */
    private static Site_Configuration__c resolveSiteConfiguration(Payment_Link__c link) {
        Id merchantId = resolveMerchantId(link);
        if (merchantId == null) {
            return null;
        }

        /*
         * Built from PayForceCheckoutDesign.selectClause() rather than written out here, so the
         * fields this query fetches and the fields the builder reads cannot fall out of step. A
         * hand-maintained column list is exactly how the preview and the checkout drifted apart.
         *
         * Dynamic, but not injectable: the clause is a compile-time constant from that class and
         * merchantId is a bound Id variable.
         */
        List<Site_Configuration__c> configurations = Database.query(
            'SELECT ' + PayForceCheckoutDesign.selectClause() +
            ' FROM Site_Configuration__c' +
            ' WHERE Merchant__c = :merchantId AND Is_Active__c = TRUE' +
            ' ORDER BY LastModifiedDate DESC' +
            ' LIMIT 50'
        );

        if (configurations.isEmpty()) {
            return null;
        }
        for (Site_Configuration__c configuration : configurations) {
            if (link.Site_Configuration__c != null && configuration.Id == link.Site_Configuration__c) {
                return configuration;
            }
        }
        return configurations[0];
    }

    /**
     * The six theme keys the LWC expands into the --pf-* custom properties.
     *   ground <- Background_Color__c    card <- Primary_Color__c    ink <- Background_Color__c
     *   muted  <- Muted_Color__c         accent <- Accent_Color__c   font <- resolved Font_Family__c
     * The LWC derives --pf-btn, --pf-btn-ink, --pf-line and --pf-glow from these.
     */
    private static Map<String, String> buildTheme(Site_Configuration__c configuration) {
        if (configuration == null) {
            return defaultTheme();
        }

        String ground = colourOrDefault(configuration.Background_Color__c, DEFAULT_GROUND);
        String card = colourOrDefault(configuration.Primary_Color__c, DEFAULT_CARD);
        String accent = colourOrDefault(configuration.Accent_Color__c, DEFAULT_ACCENT);

        Map<String, String> theme = new Map<String, String>();
        theme.put(THEME_KEY_GROUND, ground);
        theme.put(THEME_KEY_CARD, card);
        /*
         * Ink is read off the card, not copied from the ground.
         *
         * The two were one value, which worked only while the card was dark. A merchant who sets
         * a white card - the shipped default now does - got white text on it and a page that
         * rendered as an empty box.
         */
        theme.put(THEME_KEY_INK, PayForceColour.inkOn(card));
        theme.put(THEME_KEY_BTN_INK, PayForceColour.inkOn(accent));
        theme.put(THEME_KEY_MUTED, colourOrDefault(configuration.Muted_Color__c, DEFAULT_MUTED));
        theme.put(THEME_KEY_ACCENT, accent);
        theme.put(THEME_KEY_FONT, fontStackFor(configuration.Font_Family__c));
        return theme;
    }

    private static Map<String, String> defaultTheme() {
        return new Map<String, String>{
            THEME_KEY_GROUND => DEFAULT_GROUND,
            THEME_KEY_CARD => DEFAULT_CARD,
            THEME_KEY_INK => PayForceColour.inkOn(DEFAULT_CARD),
            THEME_KEY_BTN_INK => PayForceColour.inkOn(DEFAULT_ACCENT),
            THEME_KEY_MUTED => DEFAULT_MUTED,
            THEME_KEY_ACCENT => DEFAULT_ACCENT,
            THEME_KEY_FONT => SYSTEM_FONT_STACK
        };
    }

    /**
     * Guards the inline-style write in the LWC. Anything that is not a bare hex literal - a CSS
     * function, a semicolon, a url(), an empty string - is thrown away for the Inverted default.
     */
    private static String colourOrDefault(String value, String fallback) {
        if (String.isBlank(value)) {
            return fallback;
        }
        String candidate = value.trim();
        return HEX_COLOUR.matcher(candidate).matches() ? candidate.toUpperCase() : fallback;
    }

    /** Experience Cloud CSP blocks web fonts, so every family resolves to an installed stack. */
    private static String fontStackFor(String fontFamily) {
        if (String.isBlank(fontFamily)) {
            return SYSTEM_FONT_STACK;
        }
        String stack = FONT_STACK_BY_FAMILY.get(fontFamily.trim().toLowerCase());
        return (stack == null) ? SYSTEM_FONT_STACK : stack;
    }

    private static String resolveLayout(Site_Configuration__c configuration) {
        if (configuration == null || String.isBlank(configuration.Checkout_Layout__c)) {
            return DEFAULT_LAYOUT;
        }
        return configuration.Checkout_Layout__c;
    }

    // ------------------------------------------------------------------ helpers

    private static PayForceGatewayService.AuthResult rejection(String responseCode, String message) {
        PayForceGatewayService.AuthResult result = new PayForceGatewayService.AuthResult();
        result.success = false;
        result.responseCode = responseCode;
        result.errorMessage = message;
        return result;
    }

    /** The Payment__c picklist stays the authority on which currency codes may be written. */
    private static Boolean isSupportedPaymentCurrency(String currencyCode) {
        if (String.isBlank(currencyCode)) {
            return false;
        }
        if (paymentCurrencyValues == null) {
            paymentCurrencyValues = new Set<String>();
            for (Schema.PicklistEntry entry : Payment__c.Currency__c.getDescribe().getPicklistValues()) {
                if (entry.isActive()) {
                    paymentCurrencyValues.add(entry.getValue());
                }
            }
        }
        return paymentCurrencyValues.contains(currencyCode);
    }

    private static String truncate(String value, Integer maxLength) {
        if (value == null) {
            return null;
        }
        return (value.length() > maxLength) ? value.substring(0, maxLength) : value;
    }

    /**
     * The method chip the payer had selected, or the Credit Card default when nothing usable
     * arrived. Payment_Method_Type__c is a restricted picklist - an insert carrying a value outside
     * its defined set is rejected outright, not silently coerced - so anything that is not one of
     * the checkout surface's own four chip labels falls back here rather than reaching DML at all.
     */
    private static String resolveMethodType(String methodType) {
        return (String.isNotBlank(methodType) && ALLOWED_METHOD_TYPES.contains(methodType))
            ? methodType
            : PAYMENT_METHOD_TYPE_CREDIT_CARD;
    }
}