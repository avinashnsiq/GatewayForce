/**
 * PayForceCheckoutControllerGuest
 * -------------------------------
 * The Apex entry point for the GUEST checkout experience, and nothing else. It is a deliberate
 * sibling of PayForceCheckoutController rather than an extension of it: the two audiences are
 * maintained separately, so a change to the Community checkout cannot alter what an anonymous
 * payer is served, and a change here cannot reach a signed-in one.
 *
 * WHAT MAKES THIS THE GUEST CONTROLLER
 *   Only one thing, and it is the whole of the difference: this class refuses any link that was
 *   raised for a Community payer. See requiresCommunityLogin below - that refusal is what stops
 *   this public endpoint becoming a way around the login the Community flow deliberately imposes.
 *   Everything else - the five validity rules, the branding, the instalment plan, the Stripe round
 *   trip, what gets written afterwards - matches the Community controller exactly, because the
 *   checkout page is meant to look and behave identically for both audiences.
 *
 * WHY `without sharing`
 *   An Experience Cloud Guest User reaches no Payment_Link__c through sharing, by design. Access is
 *   gated by the opaque link token instead of by record sharing.
 *
 *   The token IS the credential. Every query in this class is anchored on it, and no method accepts
 *   a record Id from the client, so a caller that cannot present a live, unexpired, unused token
 *   raised for a Guest audience learns nothing about any merchant, request or payment.
 *
 * SECURITY POSTURE
 *   Identical to the Community controller's, and it matters more here because every caller is
 *   anonymous:
 *   - No card number, expiry, CVV/CVC or gateway secret is accepted, stored, logged or transmitted
 *     by this class. The only instrument identifier that moves is the opaque token minted by
 *     Stripe's own hosted checkout; it is never written to a field, never placed in an Audit_Log__c
 *     row and never sent to the debug log.
 *   - Theme colours are re-validated against a strict hex pattern before they leave this class. The
 *     LWC writes them straight into inline `style`, so an unvalidated Site_Configuration__c value
 *     would be a CSS injection vector. Anything that is not a #rgb or #rrggbb literal is discarded
 *     and the Inverted default is used instead.
 *   - An invalid link returns the reason and nothing else - no merchant name, no amount, no invoice
 *     reference. Only the non-sensitive theme travels, so the rejection page stays on brand.
 *   - A Community link is refused with the SAME sentence a bad token gets. Saying "this link needs
 *     a login" would confirm to an anonymous prober that the token is real, which is precisely the
 *     fact the refusal exists to withhold.
 *   - getCheckoutContext never throws. Every rejection is reported through invalidReason, and an
 *     unexpected failure degrades to the generic "not valid" message rather than surfacing a stack.
 *
 * BULK POSTURE
 *   getCheckoutContext issues at most two SOQL queries and zero DML - it is cacheable, so DML is not
 *   even legal here. startCheckout and confirmCheckout issue their queries, then one callout, then a
 *   fixed number of DML statements, in that order, because DML before a callout would leave
 *   uncommitted work pending. Nothing in this class queries, updates or calls out from inside a loop.
 *
 * Field API names were read from objects/Payment_Link__c/fields/, objects/Payment_Request__c/fields/,
 * objects/Payment__c/fields/ and objects/Site_Configuration__c/fields/. Nothing here is guessed.
 */
public without sharing class PayForceCheckoutControllerGuest {
    // ------------------------------------------------------------------ contract type

    /**
     * Everything the guest checkout page needs to render, in one round trip.
     *
     * Deliberately its own type rather than a reuse of PayForceCheckoutController.CheckoutContext,
     * so the two audiences' contracts can move independently. It carries no requiresLogin: a guest
     * link never redirects to a login, and a field that is always false is a field that invites
     * somebody to set it.
     */
    public class GuestCheckoutContext {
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

        /**
         * The record the link was raised from, when there was one. Held so the page can refuse an
         * address that names a different record than the link is actually for - see the LWC's
         * recordIdMismatch. Never used to resolve the checkout: the token does that.
         */
        @AuraEnabled
        public String relatedRecordId;

        /** The merchant's Experience site root, for the post-payment hop. Null when none is set. */
        @AuraEnabled
        public String experienceSiteUrl;
        @AuraEnabled
        public Date dueDate;
        /** The moment the link stops working - the real pay-by time. dueDate is only its date, in GMT. */
        @AuraEnabled
        public Datetime expiresOn;

        /*
         * The quoted instalment plan, copied off the Payment_Request__c as it was stored rather
         * than recalculated here. A payer was quoted particular figures when the link was raised,
         * and a checkout that recomputed them could show something else after a rate change.
         */
        @AuraEnabled
        public Integer emiMonths;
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

        /** One row per instalment, each carrying whether it is already settled. */
        @AuraEnabled
        public List<PayForceEmiCalculator.Instalment> emiInstalments =
            new List<PayForceEmiCalculator.Instalment>();

        @AuraEnabled
        public Decimal emiAmountDue;

        @AuraEnabled
        public String captureType;
        @AuraEnabled
        public String layout;
        @AuraEnabled
        public Map<String, String> theme;

        /**
         * The merchant's enabled payment methods, in their configured order.
         *
         * The same list the Config Hub's Live Portal preview draws its method tabs from, so the
         * chips a merchant sees while designing are the chips a payer sees on the checkout. Stripe
         * still decides what it will actually accept - these are a statement of what the merchant
         * has switched on, not a promise the Payment Element will offer every one.
         */
        @AuraEnabled
        public List<String> paymentMethods = new List<String>();

        /**
         * The whole appearance of the page: theme, chrome, typography and the merchant's arranged
         * section and row order.
         *
         * Built by PayForceCheckoutDesign, which is also what the Config Hub's Live Portal preview
         * builds from. That shared builder is the reason a merchant's design and a payer's checkout
         * cannot drift apart - there is one resolver, not two.
         *
         * `theme` above is kept alongside it and still populated. It is the same map, and dropping
         * it would break any placement of this component that predates the surface.
         */
        @AuraEnabled
        public PayForceCheckoutDesign.Surface design;

        /**
         * Which gateway this merchant is actually on, and the two values the payer's own browser
         * needs to tokenise a card - same contract as PayForceCheckoutController.CheckoutContext's
         * own fields of these names, kept identical on purpose so payforceCheckoutSurface reads
         * either audience's context the same way.
         */
        @AuraEnabled
        public String gatewayName;
        @AuraEnabled
        public String gatewayPublicKey;
        @AuraEnabled
        public String gatewayEnvironment;
        @AuraEnabled
        public String authorizeNetApiLoginId;
    }

    /**
     * What the guest receipt overlay needs, for one payment already recorded through this class.
     *
     * A DELIBERATELY SEPARATE TYPE FROM PayForceTransactionController.TransactionDetail
     *   The receipt shown to a Community payer or an internal operator is built by that class and by
     *   PayForceMyPaymentsController, both `with sharing` and both reachable only by an authenticated
     *   user. Reusing either from here - or having this class call into either - would mean a Guest
     *   User's request eventually running a query gated by sharing rules it may not hold, or a shared
     *   helper drifting to assume a caller identity this class does not have. The field NAMES are
     *   kept identical to TransactionDetail's own where they overlap (amount, currencyCode, status,
     *   methodType, transactionToken, payerName, merchantName, merchantLogoUrl, name, capturedDate)
     *   purely so the one LWC that renders a receipt can shape either shape with the same code - that
     *   is a convenience for the component, not a coupling between the two Apex types.
     */
    public class GuestReceipt {
        @AuraEnabled public Boolean valid;
        @AuraEnabled public String invalidReason;
        @AuraEnabled public Id id;
        @AuraEnabled public String name;
        @AuraEnabled public String merchantName;
        @AuraEnabled public String merchantLogoUrl;
        @AuraEnabled public Decimal amount;
        @AuraEnabled public String currencyCode;
        @AuraEnabled public String status;
        @AuraEnabled public String methodType;
        @AuraEnabled public String transactionToken;
        @AuraEnabled public String payerName;
        @AuraEnabled public Datetime capturedDate;
    }

    // ------------------------------------------------------------------ copy

    private static final String INVALID_LINK_MESSAGE = 'This payment link is not valid.';
    private static final String INACTIVE_LINK_MESSAGE = 'This payment link is no longer active.';
    private static final String EXPIRED_LINK_MESSAGE = 'This payment link has expired.';
    private static final String USED_LINK_MESSAGE = 'This payment link has already been used.';
    private static final String NO_AMOUNT_MESSAGE = 'This link has no amount to charge.';

    // ------------------------------------------------------------------ record values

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
    private static final String PAYMENT_TYPE_GENERATE_LINK = 'Generate Link';
    private static final String AUDIT_EVENT_PAYMENT_PROCESSED = 'Payment Processed';
    private static final String PAYMENT_OBJECT_API_NAME = 'Payment__c';
    private static final String DEFAULT_CURRENCY_CODE = 'USD';
    /** The internal checkout tab, namespaced. Deployed as GatewayForce__PayForce_Checkout. */
    private static final String INTERNAL_CHECKOUT_PATH = '/lightning/n/GatewayForce__PayForce_Checkout';

    /** The audience this controller exists to turn away. Matches Payment_Link__c.Recipient_User_Type__c. */
    private static final String COMMUNITY_AUDIENCE = 'Community';

    /*
     * Theme keys, palette defaults, font stacks and the hex guard all moved to
     * PayForceCheckoutDesign when the Config Hub preview and the checkout page were put behind one
     * resolver. Copies here would be a second source of truth for the very thing that had already
     * drifted once, so there are none.
     */


    // ------------------------------------------------------------------ local failure codes

    private static final String LINK_REJECTED_CODE = 'LINK_REJECTED';
    private static final String GATEWAY_UNAVAILABLE_CODE = 'GATEWAY_UNAVAILABLE';

    /** Deployed field lengths on Payment__c. */
    private static final Integer RESPONSE_CODE_MAX_LENGTH = 50;
    private static final Integer TRANSACTION_TOKEN_MAX_LENGTH = 255;
    private static final Integer ERROR_MESSAGE_MAX_LENGTH = 32768;
    private static final Integer PAYER_NAME_MAX_LENGTH = 255;

    /** Lazily described, so the picklist stays the single source of truth for legal currencies. */
    private static Set<String> paymentCurrencyValues;

    // ------------------------------------------------------------------ getCheckoutContext

    /**
     * Resolves a guest payment link into everything the page renders.
     *
     * Validation order, matching the Community controller exactly for the five shared rules, with
     * the audience gate placed first because it decides whether this controller should be answering
     * at all:
     *   0. link raised for a Community payer                      -> not valid (deliberately vague)
     *   1. blank token                                            -> not valid
     *   2. no matching Payment_Link__c                            -> not valid
     *   3. Status__c is not Active                                -> no longer active
     *   4. Expiry_Date__c is in the past                          -> expired
     *   5. Use_Count__c at or above Max_Allowed_Uses__c when set  -> already used
     *
     * Never throws. A rejection is a populated invalidReason with valid false.
     */
    @AuraEnabled(cacheable=true)
    public static GuestCheckoutContext getCheckoutContext(String linkToken) {
        GuestCheckoutContext context = new GuestCheckoutContext();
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
                 * Nothing came back, and for this controller that means one thing only: the token
                 * is not a token we minted. There is no signed-in-payer case to disambiguate here
                 * the way the Community controller has to - every caller of this class is anonymous
                 * by construction, so the generic message is both the safe answer and the true one.
                 */
                context.invalidReason = INVALID_LINK_MESSAGE;
                return context;
            }

            /*
             * THE AUDIENCE GATE - the reason this class exists as its own entry point.
             *
             * This method is reachable by an unauthenticated Guest User. A link raised for a
             * Community payer is one the merchant deliberately chose to put behind a login, so
             * serving it here would let anyone holding the token skip that login entirely - not a
             * cosmetic difference but a straight bypass of the Community flow's whole point.
             *
             * Refused with the generic sentence rather than an explanatory one. "Sign in to pay
             * this" would confirm to an anonymous caller that the token they presented is a real,
             * live token, which is exactly the fact worth withholding from someone guessing.
             *
             * Branding is resolved first, so the refusal still renders in the merchant's colours.
             */
            Site_Configuration__c configuration = resolveSiteConfiguration(link);
            /*
             * One resolver for both audiences AND for the Config Hub preview. See
             * PayForceCheckoutDesign: theme and layout are read back off the surface rather than
             * computed here, so this controller cannot disagree with what the merchant designed.
             */
            context.design = PayForceCheckoutDesign.build(configuration);
            context.theme = context.design.theme;
            context.layout = context.design.layout;

            if (requiresCommunityLogin(link)) {
                context.invalidReason = INVALID_LINK_MESSAGE;
                return context;
            }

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
            context.paymentMethods = enabledMethodsFor(resolveMerchantId(link), context.currencyCode);
            context.experienceSiteUrl = siteUrlFor(resolveMerchantId(link));
            applyGatewayInfo(context, resolveMerchantId(link));
            return context;
        } catch (Exception e) {
            // A checkout page must never render a stack trace to a guest. Degrade to the generic
            // rejection and leave the diagnosis in the debug log.
            System.debug(
                LoggingLevel.ERROR,
                'PayForceCheckoutControllerGuest.getCheckoutContext failed - ' +
                    e.getTypeName() + ': ' + e.getMessage()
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
            context.experienceSiteUrl = null;
            return context;
        }
    }

    /**
     * Tells the page which gateway it is rendering for - see PayForceCheckoutController's identical
     * method for the full reasoning. Duplicated rather than shared, matching this class's own
     * "deliberate sibling" design: the two audiences are kept independent on purpose.
     */
    private static void applyGatewayInfo(GuestCheckoutContext context, Id merchantId) {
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
                // Same reasoning as PayForceCheckoutController.applyGatewayInfo: the Client ID is
                // safe for the payer's browser, like a Stripe publishable key, and travels through
                // the same field. The Secret is never read here.
                context.gatewayPublicKey = gateway.PayPal_Client_Id__c;
            }
        } catch (PayForceGatewayService.GatewayException e) {
            // No active connection. context.gatewayName stays null; see the header above.
        }
    }

    // ------------------------------------------------------------------ authorizePayment

    /**
     * Places a hold against the link's amount using an opaque payment method token - the Guest
     * sibling of PayForceCheckoutController.authorizePayment, for the same reason every other method
     * pair in this class is duplicated rather than shared. See that method for the full contract:
     * this one re-validates the token with the same rules getCheckoutContext applies, refuses a
     * Community-audience link the same way requiresCommunityLogin already does elsewhere in this
     * class, and records exactly one Payment__c either way.
     */
    @AuraEnabled
    public static PayForceGatewayService.AuthResult authorizePayment(String linkToken, String paymentMethodToken) {
        if (String.isBlank(linkToken)) {
            return rejection(LINK_REJECTED_CODE, INVALID_LINK_MESSAGE);
        }

        Payment_Link__c link = findLinkByToken(linkToken);
        if (link == null || requiresCommunityLogin(link)) {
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
            result = PayForceGatewayService.authorize(
                resolveMerchantId(link), amount, currencyCode, paymentMethodToken, link.Link_Token__c
            );
        } catch (PayForceGatewayService.GatewayException e) {
            return rejection(GATEWAY_UNAVAILABLE_CODE, e.getMessage());
        }

        PayForceAutoCapture.attempt(gateway, result);
        persistOutcome(link, gateway, amount, currencyCode, result, null);
        return result;
    }

    // ------------------------------------------------------------------ Braintree

    /**
     * Hands the page a Braintree client token for this link - the Guest sibling of
     * PayForceCheckoutController.prepareBraintreeCheckout. The token starts Braintree's browser SDK, which
     * mounts Hosted Fields (cards) and the us-bank-account component (ACH) on our own page; what the payer
     * types never reaches Apex, only the single-use nonce Braintree's iframes return, which then goes through
     * authorizePayment / authorizeBankPayment exactly as an Authorize.Net token does.
     *
     * Same link rules as authorizePayment, including the refusal of a Community-audience link.
     */
    @AuraEnabled
    public static PayForceBraintreeAdapter.ClientTokenResult prepareBraintreeCheckout(String linkToken) {
        PayForceBraintreeAdapter.ClientTokenResult rejected = new PayForceBraintreeAdapter.ClientTokenResult();
        rejected.success = false;

        Payment_Link__c link = String.isBlank(linkToken) ? null : findLinkByToken(linkToken);
        if (link == null || requiresCommunityLogin(link)) {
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
     * Debits a bank account (Authorize.Net eCheck) with an opaque Accept.js token - the Guest sibling
     * of PayForceCheckoutController.authorizeBankPayment, duplicated for the same reason every other
     * method pair in this class is. See that method for the full reasoning; in short, an eCheck is
     * one authCaptureTransaction with no capture step, PayForceAutoCapture is not run, and a success
     * is recorded as Pending because the debit has been accepted for processing, not settled.
     *
     * Same link rules as authorizePayment, including the refusal of a Community-audience link.
     */
    @AuraEnabled
    public static PayForceGatewayService.AuthResult authorizeBankPayment(
        String linkToken, String paymentMethodToken, String payerName, String bankName
    ) {
        if (String.isBlank(linkToken)) {
            return rejection(LINK_REJECTED_CODE, INVALID_LINK_MESSAGE);
        }

        Payment_Link__c link = findLinkByToken(linkToken);
        if (link == null || requiresCommunityLogin(link)) {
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

        // No PayForceAutoCapture.attempt: there is nothing to capture.
        persistBankPayment(link, gateway, amount, currencyCode, result, payerName);
        return result;
    }

    /** The one currency an eCheck accepts. */
    private static final String BANK_PAYMENT_CURRENCY = 'USD';

    /**
     * Writes the outcome of a bank debit as the Guest: Pending on acceptance (the link is spent by
     * PayForce_Settlement__e, because a Guest cannot Edit it), Failed with the gateway's reason
     * otherwise. See PayForceCheckoutController.persistBankPayment for why Pending and why the link is
     * spent, and for the fact that nothing yet promotes Pending to Captured.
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

        if (accepted && payment.Id != null) {
            Database.SaveResult published = EventBus.publish(
                new PayForce_Settlement__e(Payment_Link_Id__c = link.Id, Payment_Id__c = payment.Id)
            );
            if (!published.isSuccess()) {
                for (Database.Error error : published.getErrors()) {
                    System.debug(
                        LoggingLevel.ERROR,
                        'Could not publish the settlement for payment link ' + link.Id + ': ' +
                            error.getStatusCode() + ' - ' + error.getMessage() +
                            ' The payment is recorded; the link use count and request status are not.'
                    );
                }
            }
        }

        PayForceAuditLogger.log(
            AUDIT_EVENT_PAYMENT_PROCESSED,
            payment.Id,
            PAYMENT_OBJECT_API_NAME,
            (accepted ? 'ACH debit submitted, pending settlement: ' : 'ACH debit failed: ') + currencyCode + ' ' +
                String.valueOf(amount) + ' on guest payment link ' + link.Name + ' through ' +
                ((gateway == null) ? 'unknown gateway' : gateway.Name) + '. ' +
                (accepted
                    ? 'Gateway transaction token: ' + result.transactionToken + '.'
                    : 'Gateway response code: ' + (result == null ? null : result.responseCode) + '.')
        );
    }

    // ------------------------------------------------------------------ PayPal

    /**
     * Opens a PayPal order for a guest link and hands back the approval URL - the Guest sibling of
     * PayForceCheckoutController.createPayPalOrder, duplicated for the same reason every other
     * method pair in this class is. Same link rules as authorizePayment, including the refusal of
     * a Community-audience link.
     */
    /**
     * @param channel  PayForcePayPalAdapter.CHANNEL_REDIRECT or CHANNEL_CARD (Card Fields). A blank
     *                 value is treated as CHANNEL_REDIRECT. Not overloaded onto a two-argument
     *                 signature - Apex refuses to deploy two @AuraEnabled methods of the same name -
     *                 so every caller passes it explicitly, matching PayForceCheckoutController's twin.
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
        if (link == null || requiresCommunityLogin(link)) {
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
            rejected.errorMessage = NO_AMOUNT_MESSAGE;
            return rejected;
        }
        String currencyCode = resolveCurrencyCode(link);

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
     * Takes the money for a PayPal order the payer has just approved, as the Guest. See
     * PayForceCheckoutController.capturePayPalOrder for why there is no separate capture step to
     * hold and no PayForceAutoCapture.attempt.
     */
    @AuraEnabled
    public static PayForceGatewayService.AuthResult capturePayPalOrder(String linkToken, String payPalOrderId) {
        if (String.isBlank(linkToken) || String.isBlank(payPalOrderId)) {
            return rejection(LINK_REJECTED_CODE, INVALID_LINK_MESSAGE);
        }
        Payment_Link__c link = findLinkByToken(linkToken);
        if (link == null || requiresCommunityLogin(link)) {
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
     * Writes the outcome of a PayPal capture as the Guest: Captured on acceptance (or Pending for
     * PayPal's own further-review state), the link spent by PayForce_Settlement__e because a Guest
     * cannot Edit it - see PayForceCheckoutController.persistPayPalPayment for the full reasoning,
     * unchanged here except for how the settlement crosses to the Automated Process user.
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
            Database.SaveResult published = EventBus.publish(
                new PayForce_Settlement__e(Payment_Link_Id__c = link.Id, Payment_Id__c = payment.Id)
            );
            if (!published.isSuccess()) {
                for (Database.Error error : published.getErrors()) {
                    System.debug(
                        LoggingLevel.ERROR,
                        'Could not publish the settlement for payment link ' + link.Id + ': ' +
                            error.getStatusCode() + ' - ' + error.getMessage() +
                            ' The payment is recorded; the link use count and request status are not.'
                    );
                }
            }
        }

        PayForceAuditLogger.log(
            AUDIT_EVENT_PAYMENT_PROCESSED,
            payment.Id,
            PAYMENT_OBJECT_API_NAME,
            (accepted ? 'PayPal payment captured: ' : 'PayPal payment failed: ') + currencyCode + ' ' +
                String.valueOf(amount) + ' on guest payment link ' + link.Name + ' through ' +
                ((gateway == null) ? 'unknown gateway' : gateway.Name) + '. ' +
                (accepted
                    ? 'Gateway transaction token: ' + result.transactionToken + '.'
                    : 'Gateway response code: ' + (result == null ? null : result.responseCode) + '.')
        );
    }

    // ------------------------------------------------------------------ Razorpay

    /**
     * Opens a Razorpay Order for a guest link - the Guest sibling of
     * PayForceCheckoutController.prepareRazorpayCheckout, duplicated for the same reason every other
     * method pair in this class is. Same link rules as authorizePayment, including the refusal of a
     * Community-audience link.
     */
    @AuraEnabled
    public static PayForceRazorpayAdapter.OrderResult prepareRazorpayCheckout(String linkToken) {
        PayForceRazorpayAdapter.OrderResult rejected = new PayForceRazorpayAdapter.OrderResult();
        rejected.success = false;

        Payment_Link__c link = String.isBlank(linkToken) ? null : findLinkByToken(linkToken);
        if (link == null || requiresCommunityLogin(link)) {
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
            rejected.errorMessage = NO_AMOUNT_MESSAGE;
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
     * Verifies and records a payment the payer has just made in Razorpay's window, as the Guest. See
     * PayForceCheckoutController.confirmRazorpayPayment for why the browser's word is checked and what
     * is compared.
     */
    @AuraEnabled
    public static PayForceGatewayService.AuthResult confirmRazorpayPayment(
        String linkToken, String razorpayOrderId, String razorpayPaymentId, String razorpaySignature, String payerName
    ) {
        if (String.isBlank(linkToken) || String.isBlank(razorpayOrderId) || String.isBlank(razorpayPaymentId)) {
            return rejection(LINK_REJECTED_CODE, INVALID_LINK_MESSAGE);
        }
        Payment_Link__c link = findLinkByToken(linkToken);
        if (link == null || requiresCommunityLogin(link)) {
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

        // See the Community twin: a request that never matched a real payment of this link is not recorded.
        if (result != null && result.success != true && String.isBlank(result.transactionToken)) {
            return result;
        }
        persistRazorpayPayment(link, gateway, amount, currencyCode, result, payerName);
        return result;
    }

    /**
     * Writes the outcome of a Razorpay payment as the Guest: Captured on acceptance, with the method the
     * payer really used, the link spent by PayForce_Settlement__e because a Guest cannot Edit it - see
     * PayForceCheckoutController.persistRazorpayPayment.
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
            Database.SaveResult published = EventBus.publish(
                new PayForce_Settlement__e(Payment_Link_Id__c = link.Id, Payment_Id__c = payment.Id)
            );
            if (!published.isSuccess()) {
                for (Database.Error error : published.getErrors()) {
                    System.debug(
                        LoggingLevel.ERROR,
                        'Could not publish the settlement for payment link ' + link.Id + ': ' +
                            error.getStatusCode() + ' - ' + error.getMessage() +
                            ' The payment is recorded; the link use count and request status are not.'
                    );
                }
            }
        }

        PayForceAuditLogger.log(
            AUDIT_EVENT_PAYMENT_PROCESSED,
            payment.Id,
            PAYMENT_OBJECT_API_NAME,
            (accepted ? 'Razorpay payment captured: ' : 'Razorpay payment failed: ') + currencyCode + ' ' +
                String.valueOf(amount) + ' on guest payment link ' + link.Name + ' through ' +
                ((gateway == null) ? 'unknown gateway' : gateway.Name) + '. ' +
                (accepted
                    ? 'Gateway transaction token: ' + result.transactionToken + '.'
                    : 'Gateway response code: ' + (result == null ? null : result.responseCode) + '.')
        );
    }

    // ------------------------------------------------------------------ startCheckout

    /**
     * Opens a Stripe hosted checkout session for a guest link and hands back its URL.
     *
     * There is no card field on the page and there cannot be one: Lightning only loads an external
     * script from a static resource, a CSP Trusted Site has no script-src to grant, and Stripe does
     * not permit self-hosting its script. Letting Stripe render the form is not a compromise, it is
     * the stronger position - no card data and no third-party script touch anything we control.
     *
     * The token is re-validated here with the same rules getCheckoutContext applies, audience gate
     * included. A cached context is not a permission, and the link may have expired or been spent
     * since the page loaded.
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
        // The same gate getCheckoutContext applies, re-applied. A caller that skips the page and
        // posts straight to this method must not get further than one that does not.
        if (requiresCommunityLogin(link)) {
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
         * falls through to the link's own amount.
         */
        Decimal selected = amountForInstalments(link, parseInstalments(instalments));
        if (selected != null) {
            amount = selected;
        }
        if (amount == null || amount <= 0) {
            rejected.errorMessage = NO_AMOUNT_MESSAGE;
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
         * Where Stripe sends the payer back: the caller's own address first, then the configured
         * Experience site, and only then the internal tab. The tab is named through the constant so
         * the two places that build this URL cannot drift apart.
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

    // ------------------------------------------------------------------ on-page payment

    /**
     * Mints what the page needs to collect a card IN OUR OWN LAYOUT rather than at Stripe's.
     *
     * Returns the merchant's publishable key and a client secret for a fresh manual-capture
     * PaymentIntent. Stripe Elements mounts against those two values, the payer types their card
     * into Stripe's own iframes inside our page, and Stripe confirms the intent directly from the
     * browser. Nothing card-shaped passes through Apex at any point in that exchange.
     *
     * NOT cacheable, deliberately. A client secret authorises confirming one specific payment, and
     * caching one would hand a later visitor the previous payer's intent.
     *
     * Every gate getCheckoutContext applies is applied again here, audience gate included: a cached
     * page is not a permission, and this method is the one that creates something chargeable.
     */
    @AuraEnabled
    public static PayForceStripeAdapter.IntentResult preparePayment(String linkToken, String instalments) {
        PayForceStripeAdapter.IntentResult rejected = new PayForceStripeAdapter.IntentResult();

        if (String.isBlank(linkToken)) {
            rejected.errorMessage = INVALID_LINK_MESSAGE;
            return rejected;
        }
        Payment_Link__c link = findLinkByToken(linkToken);
        if (link == null || requiresCommunityLogin(link)) {
            rejected.errorMessage = INVALID_LINK_MESSAGE;
            return rejected;
        }
        String linkRejection = invalidReasonFor(link);
        if (linkRejection != null) {
            rejected.errorMessage = linkRejection;
            return rejected;
        }

        Decimal amount = (link.Payment_Request__r == null) ? null : link.Payment_Request__r.Amount__c;
        // An instalment selection only ever narrows the charge - see amountForInstalments.
        Decimal selected = amountForInstalments(link, parseInstalments(instalments));
        if (selected != null) {
            amount = selected;
        }
        if (amount == null || amount <= 0) {
            rejected.errorMessage = NO_AMOUNT_MESSAGE;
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
            /*
             * Named rather than generic. This one is a setup gap an admin can actually close, and
             * it is not a secret: it says a public key is missing, not that a link is bad.
             */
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

        return PayForceStripeAdapter.createPaymentIntent(
            gateway.Named_Credential_API_Name__c, amount, resolveCurrencyCode(link),
            describeFor(link), linkToken, gateway.Publishable_Key__c, idempotencyScope
        );
    }

    /**
     * Mints what the page needs to collect a US bank account (ACH Direct Debit) IN OUR OWN LAYOUT,
     * exactly as preparePayment does for a card. Every gate getCheckoutContext applies is applied
     * again here, audience gate included - a cached page is not a permission.
     *
     * A separate method rather than a parameter on preparePayment, for the same reason the Community
     * controller keeps its own prepareBankPayment separate from preparePayment: Salesforce refuses
     * two @AuraEnabled methods of the same name, and this is only ever called after the payer has
     * already picked the "ACH" chip on the checkout page.
     */
    @AuraEnabled
    public static PayForceStripeAdapter.IntentResult prepareBankPayment(String linkToken, String instalments) {
        PayForceStripeAdapter.IntentResult rejected = new PayForceStripeAdapter.IntentResult();

        if (String.isBlank(linkToken)) {
            rejected.errorMessage = INVALID_LINK_MESSAGE;
            return rejected;
        }
        Payment_Link__c link = findLinkByToken(linkToken);
        if (link == null || requiresCommunityLogin(link)) {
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
            rejected.errorMessage = NO_AMOUNT_MESSAGE;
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
        return PayForceStripeAdapter.createBankPaymentIntent(
            gateway.Named_Credential_API_Name__c, amount, resolveCurrencyCode(link),
            describeFor(link), linkToken, gateway.Publishable_Key__c, idempotencyScope
        );
    }

    /**
     * Mints what the page needs to collect a UPI payment IN OUR OWN LAYOUT - the Guest sibling of
     * PayForceCheckoutController.prepareUpiPayment, duplicated for the same reason every other
     * method pair in this class is. Same link rules as prepareBankPayment, including the refusal of
     * a Community-audience link, plus a currency refusal of its own: UPI only ever settles in
     * rupees, and the chip is already hidden client-side for any other currency (enabledMethodsFor).
     */
    @AuraEnabled
    public static PayForceStripeAdapter.IntentResult prepareUpiPayment(String linkToken, String instalments) {
        PayForceStripeAdapter.IntentResult rejected = new PayForceStripeAdapter.IntentResult();

        if (String.isBlank(linkToken)) {
            rejected.errorMessage = INVALID_LINK_MESSAGE;
            return rejected;
        }
        Payment_Link__c link = findLinkByToken(linkToken);
        if (link == null || requiresCommunityLogin(link)) {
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
            rejected.errorMessage = NO_AMOUNT_MESSAGE;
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
     * The page is not trusted with the outcome. It hands over an intent id, and this method reads
     * that intent back from Stripe: an intent that is not authorised, or whose metadata names a
     * different link, is refused and nothing is written. That is the same posture confirmCheckout
     * takes for the hosted flow, for the same reason - the browser can say anything.
     */
    @AuraEnabled
    public static PayForceGatewayService.AuthResult confirmPayment(
        String linkToken, String intentId, String instalments, String payerName, String methodType
    ) {
        /*
         * NOTHING IN HERE MAY THROW.
         *
         * By the time this runs the gateway has already authorised the card - the money is held.
         * An exception escaping to the LWC becomes "A processing error occurred", which tells the
         * payer nothing, tells us nothing, and leaves an authorisation at the gateway with no record
         * of it in Salesforce. That happened: an intent reached requires_capture while this method
         * threw and wrote nothing.
         *
         * Every failure is caught below and reported as a failed AuthResult carrying its own reason,
         * so the page can say something true and the cause is in the debug log rather than lost.
         *
         * payerName is the Customer or Name on Card field the payer typed - never validated, never
         * shown back to anyone but an internal operator on the transaction list, and blank is a
         * completely ordinary value: nothing requires a payer to type a name at all.
         *
         * methodType is which chip - Credit Card, Debit Card, ACH, Apple Pay - was selected when
         * they paid. Every field collected here is a card regardless of the chip (this flow only
         * ever mounts Stripe's card Elements), so this is a display label the payer chose, not an
         * instruction about how to process the charge - resolveMethodType inside persistOutcome
         * checks it against the picklist's own values before it is ever written.
         */
        try {
            return confirmPaymentInner(linkToken, intentId, instalments, payerName, methodType);
        } catch (Exception e) {
            System.debug(
                LoggingLevel.ERROR,
                'PayForceCheckoutControllerGuest.confirmPayment failed AFTER the gateway authorised intent ' + intentId +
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
        String linkToken, String intentId, String instalments, String payerName, String methodType
    ) {
        if (String.isBlank(linkToken) || String.isBlank(intentId)) {
            return rejection(LINK_REJECTED_CODE, INVALID_LINK_MESSAGE);
        }
        Payment_Link__c link = findLinkByToken(linkToken);
        if (link == null || requiresCommunityLogin(link)) {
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
             * does not reject outright - see pendingVerification's own header.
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
         * Which instalments this settled, reconciled against the money Stripe says it took rather
         * than taken on the page's word. Identical rule to confirmCheckout: if the claim and the
         * charge disagree the payment is still recorded, because it happened, but nothing is marked
         * settled - the honest answer to "which ones did this pay" is then unknown.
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
                    'PayForceCheckoutControllerGuest.confirmPayment: instalments claimed ' + instalments +
                        ' are worth ' + selected + ' but Stripe charged ' + charged +
                        ' - the payment is recorded and no instalment is marked settled.'
                );
            }
        }

        PayForceAutoCapture.attempt(gateway, result);
        persistOutcome(link, gateway, amount, resolveCurrencyCode(link), result, settled, payerName, methodType);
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
     * IDEMPOTENT ON Gateway_Transaction_Token__c - see PayForceCheckoutController's own copy of this
     * comment for why: a payer can reach this method more than once for the same intent, and without
     * the check each call inserted a fresh Payment__c, leaving several rows for one real attempt.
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

    // ------------------------------------------------------------------ confirmCheckout

    /**
     * Confirms a returning guest payer, and only then records the payment.
     *
     * The payer arrives back over a URL they could have typed, so nothing about the redirect is
     * evidence. Stripe is asked what the session actually did and its answer is the only thing
     * written. A session that names a different link than the one on screen is refused outright -
     * that is somebody replaying somebody else's success URL against their own invoice.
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
        // Third and last application of the audience gate. A Community payment is never recorded
        // through the guest controller, whatever happened at Stripe.
        if (requiresCommunityLogin(link)) {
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
                    'PayForceCheckoutControllerGuest.confirmCheckout: instalments claimed ' + instalments +
                        ' are worth ' + selected + ' but Stripe charged ' + charged +
                        ' - the payment is recorded and no instalment is marked settled.'
                );
            }
        }

        PayForceAutoCapture.attempt(gateway, result);
        persistOutcome(link, gateway, amount, resolveCurrencyCode(link), result, settled);
        return result;
    }

    // ------------------------------------------------------------------ receipt

    /**
     * The receipt for one payment just recorded through this class, for the guest checkout page to
     * show right after confirmPayment/confirmCheckout succeeds.
     *
     * GATED BY THE LINK TOKEN, NOT BY THE PAYMENT ID ALONE
     *   An unauthenticated caller supplying only a Payment__c id would be one guessed 15-character
     *   string away from reading a stranger's receipt - amount, payer name, merchant. The token is
     *   this class's one credential everywhere else, so it is the credential here too: the payment
     *   must belong to the SAME link the token resolves to, checked with a bound WHERE clause rather
     *   than by comparing ids in Apex, so a mismatch is refused by the query itself.
     *
     * Never throws, for the same reason getCheckoutContext never does - a receipt page must not
     * render a stack trace to a guest. A rejection is a populated invalidReason with valid false.
     */
    @AuraEnabled
    public static GuestReceipt getReceipt(String linkToken, Id paymentId) {
        GuestReceipt out = new GuestReceipt();
        out.valid = false;
        try {
            if (String.isBlank(linkToken) || paymentId == null) {
                out.invalidReason = INVALID_LINK_MESSAGE;
                return out;
            }
            Payment_Link__c link = findLinkByToken(linkToken);
            if (link == null || requiresCommunityLogin(link)) {
                out.invalidReason = INVALID_LINK_MESSAGE;
                return out;
            }

            List<Payment__c> rows = [
                SELECT Id, Name, Amount__c, Currency__c, Status__c, Payment_Method_Type__c,
                       Gateway_Transaction_Token__c, Payer_Name__c, Processed_Date__c
                FROM Payment__c
                WHERE Id = :paymentId AND Payment_Link__c = :link.Id
                LIMIT 1
            ];
            if (rows.isEmpty()) {
                out.invalidReason = INVALID_LINK_MESSAGE;
                return out;
            }
            Payment__c payment = rows[0];

            /*
             * The same design resolver the checkout page itself rendered from, so the receipt's logo
             * and merchant name cannot disagree with what the payer already saw on the checkout - and
             * so this stays inside this class's own `without sharing` context rather than reaching
             * into PayForceCheckoutDesign's sibling helper for a second, differently-scoped query.
             */
            Merchant__c merchant = resolveMerchant(link);
            PayForceCheckoutDesign.Surface design = PayForceCheckoutDesign.build(resolveSiteConfiguration(link));

            out.valid = true;
            out.id = payment.Id;
            out.name = payment.Name;
            out.merchantName = (merchant == null) ? null : merchant.Name;
            out.merchantLogoUrl = design.logoUrl;
            out.amount = payment.Amount__c;
            out.currencyCode = payment.Currency__c;
            out.status = payment.Status__c;
            out.methodType = payment.Payment_Method_Type__c;
            out.transactionToken = payment.Gateway_Transaction_Token__c;
            out.payerName = payment.Payer_Name__c;
            out.capturedDate = payment.Processed_Date__c;
            return out;
        } catch (Exception e) {
            System.debug(
                LoggingLevel.ERROR,
                'PayForceCheckoutControllerGuest.getReceipt failed - ' + e.getTypeName() + ': ' + e.getMessage()
            );
            GuestReceipt failed = new GuestReceipt();
            failed.valid = false;
            failed.invalidReason = INVALID_LINK_MESSAGE;
            return failed;
        }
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
     *
     * @param settledInstalments instalment numbers this payment covers, or null when the payment
     *        is not part of an instalment plan - in which case the request moves to Paid on the
     *        first successful payment.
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
     *        the caller has no name to offer - the hosted-checkout flow above, or a payer who left
     *        both fields blank. Never validated beyond a length truncation: it is a display label
     *        for an internal operator, not an instruction, and is not sent to the gateway from here.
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
         * The Source_Record__c snapshot is deliberately NOT copied across. This runs as the Guest
         * User, and pointing a lookup at a record costs record access to it, not merely permission
         * to see the field - Salesforce refuses the whole insert with
         * INSUFFICIENT_ACCESS_ON_CROSS_REFERENCE_ENTITY. Granting a Guest User that access would
         * open every snapshot, each carrying the name and amount of the record it came from, to
         * anyone on the internet. Nothing is lost: Payment_Request__c.Related_Record__c still holds
         * the snapshot, and the transactions table falls back to Related_Record_Id__c here.
         */
        if (link.Payment_Request__r != null) {
            payment.Related_Record_Id__c = link.Payment_Request__r.Related_Record_Id__c;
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
         * The rest of the bookkeeping happens somewhere else, on purpose.
         *
         * Spending the link and moving the request are UPDATES, and a Guest User can never perform
         * them: Salesforce refuses Edit on a custom object to that licence, so a guest profile
         * downgrades it to Read and a permission set will not deploy it at all. Attempting it inline
         * threw System.NoAccessException and rolled back the payment inserted above - Stripe holding
         * an authorisation with nothing recorded against it.
         *
         * Publishing instead hands the work to PayForceSettlementHandler, which runs as the
         * Automated Process user. PublishAfterCommit means a transaction that rolls back publishes
         * nothing, so a link is never spent for a payment that was not saved.
         *
         * Both audiences take this path. The Community payer could update these records directly,
         * but two ways of settling the same payment is one more than is worth maintaining.
         */
        if (authorized && payment.Id != null) {
            Database.SaveResult published = EventBus.publish(
                new PayForce_Settlement__e(
                    Payment_Link_Id__c = link.Id,
                    Payment_Id__c = payment.Id,
                    Settled_Instalments__c = (settledInstalments == null || settledInstalments.isEmpty())
                        ? null
                        : String.join(settledInstalments, ',')
                )
            );
            if (!published.isSuccess()) {
                for (Database.Error error : published.getErrors()) {
                    System.debug(
                        LoggingLevel.ERROR,
                        'Could not publish the settlement for payment link ' + link.Id + ': ' +
                            error.getStatusCode() + ' - ' + error.getMessage() +
                            ' The payment is recorded; the link use count and request status are not.'
                    );
                }
            }
        }

        // The detail carries the opaque gateway transaction token and the response code only. No
        // instrument identifier ever reaches the audit trail.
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
            ' on guest payment link ' +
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

    // ------------------------------------------------------------------ the audience gate

    /**
     * Whether this link belongs to the Community flow and must therefore not be served here.
     *
     * Read off Payment_Link__c.Recipient_User_Type__c, which the link generator stamps when the
     * link is raised - the same field PayForceCheckoutController reads to decide whether to send a
     * payer to login. A link with no value, or one raised before the field carried a value, is
     * treated as a guest link: Guest is the picklist's own default and the field is how a merchant
     * opts a link INTO the login, not out of it.
     */
    private static Boolean requiresCommunityLogin(Payment_Link__c link) {
        return link != null && COMMUNITY_AUDIENCE.equalsIgnoreCase(link.Recipient_User_Type__c);
    }

    // ------------------------------------------------------------------ link resolution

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

    /**
     * The merchant's enabled payment methods, in the order the merchant arranged them.
     *
     * Read from the same Payment_Method__c rows the Config Hub's preview reads, so neither side can
     * show a method the other does not. Never throws: a merchant with no methods configured gets an
     * empty list and the checkout simply renders no chips, which is the truthful answer.
     *
     * UPI is filtered out here regardless of the merchant's own toggle unless this link's own
     * currency is INR - see PayForceCheckoutController's identical copy of this method for the full
     * reasoning.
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

    /**
     * One selective query on the unique, external-id Link_Token__c. Returns null when nothing
     * matches. The token is the only client-supplied value that ever reaches a filter in this class.
     */
    private static Payment_Link__c findLinkByToken(String linkToken) {
        // Must run before trim(): a null linkToken here throws a NullPointerException that
        // getCheckoutContext's outer try/catch swallows into a generic invalid result, which looks
        // identical to "no such link".
        if (String.isBlank(linkToken)) {
            return null;
        }
        String token = linkToken.trim();
        // Never the token's own value: it is a bearer credential, and a debug log is not a secret
        // store. Length alone is enough to tell a truncated token from a missing one.
        System.debug(LoggingLevel.DEBUG, 'PayForceCheckoutControllerGuest: token length ' + token.length());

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
                /*
                 * Related_Record__c is deliberately NOT selected, where the Community controller
                 * selects it.
                 *
                 * It is the lookup to the Source_Record__c snapshot, and this class never reads it:
                 * persistOutcome copies Related_Record_Id__c onto the payment and leaves the
                 * snapshot alone on purpose, because pointing a guest's insert at that record would
                 * cost record access to an object carrying every other customer's name and amount.
                 *
                 * Selecting a field the Guest User has no FLS for does not merely return null - it
                 * throws QueryException, which getCheckoutContext's outer catch turns into the
                 * generic "not valid" message. A live, perfectly good link read as invalid for
                 * exactly this reason until the column came out. The alternative, granting the guest
                 * FLS on it, would be granting access to reach something this class must not touch.
                 */
                Payment_Request__r.Amount__c,
                Payment_Request__r.Due_Date__c,
                Payment_Request__r.EMI_Months__c,
                Payment_Request__r.EMI_Principal_Amount__c,
                Payment_Request__r.EMI_Instalments_Paid__c,
                Payment_Request__r.EMI_Interest_Rate__c,
                Payment_Request__r.EMI_Monthly_Amount__c,
                Payment_Request__r.EMI_Total_Payable__c,
                Payment_Request__r.EMI_No_Cost__c,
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
     * populated - a link raised from a Payment_Request__c carries the merchant on the request.
     * Resolve through the link first, then the request, so a link with an empty lookup still finds
     * its gateway, its currency and its branding instead of silently falling back to defaults.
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

    // ------------------------------------------------------------------ instalments

    /**
     * Copies the quoted instalment plan onto the context, if there is one.
     *
     * Reads the stored figures rather than recomputing them. The final instalment is derived here
     * rather than stored, because it is the only figure that follows from the others: the months
     * before it, times the monthly amount, taken off the total. Interest is derived for the same
     * reason - it is the total less the principal, and a stored copy could only ever disagree.
     */
    private static void applyEmiPlan(GuestCheckoutContext context, Payment_Request__c request) {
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
         * hand-maintained column list is exactly how the preview and the checkout drifted apart in
         * the first place.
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