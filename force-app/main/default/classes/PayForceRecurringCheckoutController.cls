/**
 * PayForceRecurringCheckoutController
 * ------------------------------------
 * The without-sharing companion to PayForceRecurringPaymentService, for the two calls a
 * Community payer's own browser makes directly to set up a subscription in place on
 * GatewayForce's own checkout page - see payforceCheckout.js's isRecurringLink branch - instead
 * of being sent to the Stripe-hosted Checkout Session PayForceRecurringPaymentService.startRecurringPayment
 * already opened for this link. That session is left untouched and simply goes unopened; Stripe
 * expires an abandoned one on its own, and nothing here depends on it completing.
 *
 * WHY WITHOUT SHARING, AND WHY IT NEVER READS Recurring_Payment__c
 *   PayForceRecurringPaymentService stays `with sharing` on purpose (see its own header):
 *   Recurring_Payment__c is not readable by a Customer Community licence under any sharing mode -
 *   `without sharing` included, measured against this org rather than assumed (see
 *   gatewayforce-community-user-probe). So this class, exactly like PayForceCheckoutController, is
 *   `without sharing` and authorises purely by the opaque link token - and it never queries
 *   Recurring_Payment__c at all, in either direction:
 *
 *     - READING what the subscription needs (amount, currency, billing interval, the payer's
 *       email) comes back from Stripe itself, off the Checkout Session already open for this link
 *       (Payment_Link__c.Link_Token__c IS that session's id) - a callout answers to a bearer secret
 *       key, not to Salesforce sharing, and the session already carries everything correctly.
 *
 *     - WRITING the result back onto Recurring_Payment__c happens later, from
 *       PayForceRecurringWebhookEventHandler (already `without sharing`, already proven to see this
 *       object from its own execution context) once Stripe's own webhooks report what actually
 *       happened - reached through PayForceWebhookResourceGuest, the one endpoint every Stripe event
 *       posts to, the same division of labour the hosted-Checkout path already used, just with
 *       customer.subscription.created taking on the role checkout.session.completed used to.
 *
 * AUTHORISATION IS THE TOKEN, NOT RECORD OWNERSHIP
 *   Exactly PayForceCheckoutController.findLinkByToken's own reasoning: holding the token is what
 *   proves the payer was sent this link. Neither method here compares Payer_Account__c against the
 *   running user.
 */
public without sharing class PayForceRecurringCheckoutController {

    private static final String LINK_STATUS_ACTIVE = 'Active';

    private static final String NOT_FOUND_MESSAGE =
        'That recurring payment no longer exists, or you do not have access to it.';

    /** Word for word PayForceCheckoutController.NO_ACCESS_MESSAGE - the payer meets the same wall
     *  for the same reason, and nothing about a subscription makes it read as a different one. */
    private static final String NO_ACCESS_MESSAGE =
        'This payment is not available to the account you are signed in with. ' +
        'Sign in with the account the payment was sent to, or ask the sender to give that account access.';

    /** Same wording PayForceRecurringPaymentService.getRecurringCheckoutUrl already uses. */
    private static final String ALREADY_SET_UP_MESSAGE =
        'This recurring payment has already been set up, or is no longer active.';

    private static final String STRIPE_ONLY_MESSAGE =
        'Recurring payments through GatewayForce are only wired for Stripe.';

    private static final String MISSING_PAYMENT_DETAILS_MESSAGE =
        'Could not confirm this subscription: missing payment details.';

    // ================================================================================
    // WRAPPERS
    // ================================================================================

    public class RecurringSetupResult {
        @AuraEnabled public Boolean success = false;
        @AuraEnabled public String clientSecret;
        @AuraEnabled public String publishableKey;
        @AuraEnabled public Decimal amount;
        @AuraEnabled public String currencyCode;
        @AuraEnabled public String frequency;
        @AuraEnabled public String customerId;
        /** The hosted Checkout Session URL, offered as a fallback only - see payforceCheckout.js. */
        @AuraEnabled public String fallbackCheckoutUrl;
        @AuraEnabled public String errorMessage;
    }

    public class RecurringConfirmResult {
        @AuraEnabled public Boolean success = false;
        /** True when the FIRST charge - distinct from setup - needs its own authentication step. */
        @AuraEnabled public Boolean requiresAction = false;
        @AuraEnabled public String paymentIntentClientSecret;
        @AuraEnabled public String errorMessage;
    }

    // ================================================================================
    // prepareRecurringSetup
    // ================================================================================

    /**
     * Opens a SetupIntent for the payer to confirm on GatewayForce's own page with Stripe.js, in
     * place of the redirect to the hosted Checkout Session startRecurringPayment already created.
     */
    @AuraEnabled
    public static RecurringSetupResult prepareRecurringSetup(String linkToken) {
        RecurringSetupResult out = new RecurringSetupResult();

        Payment_Link__c link = findLink(linkToken);
        if (link == null) {
            out.errorMessage = NO_ACCESS_MESSAGE;
            return out;
        }
        String reason = invalidReasonFor(link);
        if (reason != null) {
            out.errorMessage = reason;
            return out;
        }
        if (link.Merchant__c == null) {
            out.errorMessage = NOT_FOUND_MESSAGE;
            return out;
        }
        out.fallbackCheckoutUrl = link.Checkout_Url__c;

        Gateway_Connection__c gateway;
        try {
            gateway = PayForceGatewayService.resolveActiveGateway(link.Merchant__c);
        } catch (Exception e) {
            out.errorMessage = e.getMessage();
            return out;
        }
        if (!PayForceStripeAdapter.GATEWAY_NAME.equalsIgnoreCase(gateway.Gateway_Name__c)) {
            out.errorMessage = STRIPE_ONLY_MESSAGE;
            return out;
        }

        PayForceStripeSubscriptionAdapter.CheckoutSessionResult session =
            PayForceStripeSubscriptionAdapter.retrieveCheckoutSession(
                gateway.Named_Credential_API_Name__c, link.Link_Token__c
            );
        if (!session.success) {
            out.errorMessage = 'Could not open this subscription: ' +
                (String.isBlank(session.errorMessage) ? 'unknown error.' : session.errorMessage);
            return out;
        }

        PayForceStripeAdapter.CustomerResult customer =
            PayForceStripeAdapter.createCustomer(gateway.Named_Credential_API_Name__c, session.customerEmail);
        if (!customer.success) {
            out.errorMessage = 'Could not prepare this subscription: ' +
                (String.isBlank(customer.errorMessage) ? 'unknown error.' : customer.errorMessage);
            return out;
        }

        PayForceStripeSubscriptionAdapter.SetupIntentResult setup =
            PayForceStripeSubscriptionAdapter.createSetupIntent(
                gateway.Named_Credential_API_Name__c, customer.customerId
            );
        if (!setup.success) {
            out.errorMessage = 'Could not prepare this subscription: ' +
                (String.isBlank(setup.errorMessage) ? 'unknown error.' : setup.errorMessage);
            return out;
        }

        out.success = true;
        out.clientSecret = setup.clientSecret;
        out.publishableKey = gateway.Publishable_Key__c;
        out.amount = session.amount;
        out.currencyCode = session.currencyCode;
        out.frequency = session.frequency;
        out.customerId = customer.customerId;
        return out;
    }

    // ================================================================================
    // confirmRecurringSetup
    // ================================================================================

    /**
     * Creates the Subscription once Stripe.js has confirmed the SetupIntent in place and handed
     * back a payment method id. Amount, currency and frequency are re-read from Stripe here rather
     * than trusted from the page - the same posture PayForceGatewayService documents for every
     * other amount in this app.
     */
    @AuraEnabled
    public static RecurringConfirmResult confirmRecurringSetup(
        String linkToken, String customerId, String paymentMethodId
    ) {
        RecurringConfirmResult out = new RecurringConfirmResult();

        Payment_Link__c link = findLink(linkToken);
        if (link == null) {
            out.errorMessage = NO_ACCESS_MESSAGE;
            return out;
        }
        String reason = invalidReasonFor(link);
        if (reason != null) {
            out.errorMessage = reason;
            return out;
        }
        if (String.isBlank(customerId) || String.isBlank(paymentMethodId)) {
            out.errorMessage = MISSING_PAYMENT_DETAILS_MESSAGE;
            return out;
        }

        Gateway_Connection__c gateway;
        try {
            gateway = PayForceGatewayService.resolveActiveGateway(link.Merchant__c);
        } catch (Exception e) {
            out.errorMessage = e.getMessage();
            return out;
        }

        PayForceStripeSubscriptionAdapter.CheckoutSessionResult session =
            PayForceStripeSubscriptionAdapter.retrieveCheckoutSession(
                gateway.Named_Credential_API_Name__c, link.Link_Token__c
            );
        if (!session.success) {
            out.errorMessage = 'Could not confirm this subscription: ' +
                (String.isBlank(session.errorMessage) ? 'unknown error.' : session.errorMessage);
            return out;
        }

        PayForceStripeSubscriptionAdapter.SubscriptionCreateResult result =
            PayForceStripeSubscriptionAdapter.createSubscription(
                gateway.Named_Credential_API_Name__c, customerId, paymentMethodId,
                session.amount, session.currencyCode, session.frequency, null, link.Link_Token__c
            );

        if (result.success) {
            out.success = true;
            return out;
        }
        /*
         * The common case, not the exceptional one - see createSubscription's own header. This
         * account's current Stripe API version never attempts the first charge during creation; a
         * client secret coming back at all means Stripe is waiting on confirmCardPayment, whether or
         * not that charge will end up needing its own authentication step.
         */
        if (String.isNotBlank(result.paymentIntentClientSecret)) {
            out.requiresAction = true;
            out.paymentIntentClientSecret = result.paymentIntentClientSecret;
            return out;
        }
        out.errorMessage = 'Could not start the subscription: ' +
            (String.isBlank(result.errorMessage) ? 'unknown error.' : result.errorMessage);
        return out;
    }

    // ================================================================================
    // HELPERS
    // ================================================================================

    /** As PayForceCheckoutController.findLinkByToken, narrowed to what this class needs. */
    private static Payment_Link__c findLink(String linkToken) {
        if (String.isBlank(linkToken)) {
            return null;
        }
        String token = linkToken.trim();
        List<Payment_Link__c> links = [
            SELECT Link_Token__c, Status__c, Expiry_Date__c, Max_Allowed_Uses__c, Use_Count__c,
                   Merchant__c, Checkout_Url__c
            FROM Payment_Link__c
            WHERE Link_Token__c = :token
            LIMIT 1
        ];
        return links.isEmpty() ? null : links[0];
    }

    /** As PayForceRecurringPaymentService.getRecurringCheckoutUrl's own two validity checks. */
    private static String invalidReasonFor(Payment_Link__c link) {
        if (link.Status__c != LINK_STATUS_ACTIVE) {
            return ALREADY_SET_UP_MESSAGE;
        }
        if (link.Expiry_Date__c != null && link.Expiry_Date__c < System.now()) {
            return ALREADY_SET_UP_MESSAGE;
        }
        if (link.Max_Allowed_Uses__c != null) {
            Decimal used = (link.Use_Count__c == null) ? 0 : link.Use_Count__c;
            if (used >= link.Max_Allowed_Uses__c) {
                return ALREADY_SET_UP_MESSAGE;
            }
        }
        return null;
    }
}
