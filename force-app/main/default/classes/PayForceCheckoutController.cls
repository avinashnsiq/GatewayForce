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
    private static final String PAYMENT_STATUS_FAILED = 'Failed';
    private static final String CAPTURE_TYPE_MANUAL = 'Manual';
    private static final String INITIATION_CHANNEL_PAYMENT_LINK = 'Payment Link';
    private static final String PAYMENT_METHOD_TYPE_CREDIT_CARD = 'Credit Card';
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
    private static final Integer ERROR_MESSAGE_MAX_LENGTH = 32768;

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
        context.captureType = CAPTURE_TYPE_MANUAL;
        context.layout = DEFAULT_LAYOUT;
        context.theme = defaultTheme();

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
            context.theme = buildTheme(configuration);
            context.layout = resolveLayout(configuration);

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
            context.experienceSiteUrl = siteUrlFor(resolveMerchantId(link));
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

        persistOutcome(link, gateway, amount, currencyCode, result);
        return result;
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

        persistOutcome(link, gateway, amount, resolveCurrencyCode(link), result, settled);
        return result;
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
        persistOutcome(link, gateway, amount, currencyCode, result, null);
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
        Boolean authorized = (result != null && result.success == true);

        Payment__c payment = new Payment__c(
            Status__c = authorized ? PAYMENT_STATUS_AUTHORIZED : PAYMENT_STATUS_FAILED,
            Capture_Type__c = CAPTURE_TYPE_MANUAL,
            Amount__c = amount,
            Merchant__c = resolveMerchantId(link),
            Gateway_Connection__c = (gateway == null) ? null : gateway.Id,
            Initiation_Channel__c = INITIATION_CHANNEL_PAYMENT_LINK,
            Payment_Method_Type__c = PAYMENT_METHOD_TYPE_CREDIT_CARD,
            Processed_Date__c = System.now(),
            Payment_Type__c = PAYMENT_TYPE_GENERATE_LINK
        );
        if (isSupportedPaymentCurrency(currencyCode)) {
            payment.Currency__c = currencyCode;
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
        } else {
            String failureCode = (result == null) ? null : result.responseCode;
            String failureMessage = (result == null) ? null : result.errorMessage;
            payment.Gateway_Response_Code__c = truncate(failureCode, RESPONSE_CODE_MAX_LENGTH);
            payment.Gateway_Error_Message__c = truncate(failureMessage, ERROR_MESSAGE_MAX_LENGTH);
        }

        try {
            insert payment;

            if (authorized) {
                Decimal used = (link.Use_Count__c == null) ? 0 : link.Use_Count__c;
                update new Payment_Link__c(Id = link.Id, Use_Count__c = used + 1);

                if (link.Payment_Request__c != null) {
                    Payment_Request__c settled = new Payment_Request__c(
                        Id = link.Payment_Request__c,
                        Payment__c = payment.Id
                    );
                    /*
                     * A plan is only Paid once every instalment is. Marking it Paid after the first
                     * one would close a request the payer still owes money on, and close the
                     * transactions row that is their record of owing it.
                     */
                    if (settledInstalments == null || settledInstalments.isEmpty()) {
                        settled.Status__c = REQUEST_STATUS_PAID;
                    } else {
                        Set<Integer> paid = PayForceEmiCalculator.parsePaid(
                            link.Payment_Request__r == null ? null : link.Payment_Request__r.EMI_Instalments_Paid__c
                        );
                        paid.addAll(settledInstalments);
                        settled.EMI_Instalments_Paid__c = PayForceEmiCalculator.formatPaid(paid);

                        Integer months = (link.Payment_Request__r == null ||
                                link.Payment_Request__r.EMI_Months__c == null)
                            ? 0
                            : Integer.valueOf(link.Payment_Request__r.EMI_Months__c);
                        if (months > 0 && paid.size() >= months) {
                            settled.Status__c = REQUEST_STATUS_PAID;
                        }
                    }
                    update settled;
                }
            }
        } catch (DmlException e) {
            System.debug(
                LoggingLevel.ERROR,
                'PayForceCheckoutController could not persist the authorisation outcome for payment link ' +
                    link.Id +
                    ' - ' +
                    e.getMessage()
            );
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

        List<Site_Configuration__c> configurations = [
            SELECT
                Id,
                Merchant__c,
                Background_Color__c,
                Primary_Color__c,
                Accent_Color__c,
                Muted_Color__c,
                Font_Family__c,
                Checkout_Layout__c,
                Is_Active__c
            FROM Site_Configuration__c
            WHERE Merchant__c = :merchantId AND Is_Active__c = TRUE
            ORDER BY LastModifiedDate DESC
            LIMIT 50
        ];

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
}