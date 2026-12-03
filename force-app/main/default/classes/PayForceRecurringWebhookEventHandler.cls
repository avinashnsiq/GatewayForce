/**
 * PayForceRecurringWebhookEventHandler
 * =====================================
 * Writes what a confirmed Stripe subscription/billing event means: the Webhook_Event__c ledger row,
 * and whatever Recurring_Payment__c / Payment__c / Payment_Link__c write that event implies.
 *
 * WHY THIS IS NOT DONE IN THE ENDPOINT
 *   PayForceWebhookResourceGuest - the single endpoint every Stripe event posts to, one-time and
 *   recurring alike - runs as the site Guest User, because that is who an anonymous POST to an
 *   Experience Cloud site answers as, regardless of whether the payer behind the underlying
 *   subscription is a Community user or a Guest, since the webhook is Stripe's own server calling
 *   back, not the payer's browser. A live runAs probe proved the guest resolves zero rows for a real
 *   Payment_Link__c it does not own - exactly the wall PayForceWebhookEventHandler's own header
 *   already documents for Webhook_Event__c and Payment__c - and the Guest User licence refuses Edit on
 *   a custom object outright regardless, so nothing here could be written from that context even if it
 *   could be read. without sharing lifts neither restriction. Same boundary, same crossing as
 *   PayForceWebhookEventHandler and PayForceSettlementHandler: the endpoint publishes, and this runs
 *   in the PayForce_Recurring_Webhook__e trigger's subscriber context as the Automated Process user.
 *
 * WHY IT IS SAFE TO RUN THIS WAY
 *   The event carries Stripe's own confirmed answer, not a payload for the guest to interpret. The
 *   endpoint has already asked Stripe what the event says before publishing; only Apex can publish
 *   this event, and only after that confirmation. Merchant_Id__c keeps every lookup scoped to the
 *   merchant named in the webhook URL, the same match the endpoint always made.
 *
 * IDEMPOTENCE
 *   Stripe redelivers, and platform events are at-least-once. An event id already in the ledger is
 *   skipped whole - no second row, no second write - checked once for the whole batch. The apply
 *   methods below are themselves individually idempotent too (unchanged from when they ran inline in
 *   the controller), which matters because a genuine redelivery under a fresh Stripe event id would
 *   not be caught by the ledger check alone.
 */
public without sharing class PayForceRecurringWebhookEventHandler {

    private static final Integer ERROR_MAX = 32768; // Webhook_Event__c.Processing_Error__c

    private static final String RECURRING_STATUS_ACTIVE = 'Active';
    private static final String RECURRING_STATUS_PAST_DUE = 'Past Due';
    private static final String RECURRING_STATUS_CANCELLED = 'Cancelled';

    // Matches the value every other Captured payment in the system uses - see
    // PayForceCashPaymentService and PayForceCheckoutController.persistOutcome.
    private static final String PAYMENT_STATUS_CAPTURED = 'Captured';
    private static final String PAYMENT_TYPE_RECURRING = 'Recurring';
    // Deployed Payment__c.Payment_Method_Type__c value - see that field's own restricted picklist.
    private static final String PAYMENT_METHOD_RECURRING = 'Recurring';
    // Deployed Payment__c.Capture_Type__c / Initiation_Channel__c values - see PayForceCashPaymentService
    // and PayForceCheckoutController, which use these same two literals.
    private static final String CAPTURE_TYPE_AUTO = 'Auto';
    private static final String INITIATION_CHANNEL_PAYMENT_LINK = 'Payment Link';

    private static final Integer TRANSACTION_TOKEN_MAX = 255; // Payment__c.Gateway_Transaction_Token__c

    /**
     * Webhook_Event__c.Event_Type__c's picklist now names all five of
     * PayForceWebhookResourceGuest.RECURRING_EVENT_TYPES explicitly (added alongside this change), so the
     * ledger can finally show which subscription event a row was instead of a blanket "Other". Only
     * this endpoint's own five ever reach this handler in production - PayForceWebhookResourceGuest routes
     * everything else to the one-time path - but the picklist is restricted, so a row for any other
     * value would fail to insert outright. LEDGER_EVENT_TYPES is that same five, and ledgerEventType
     * falls back to "Other" for anything not in it, exactly as PayForceWebhookResourceGuest.mapType does
     * for a one-time event it does not recognise.
     */
    private static final Set<String> LEDGER_EVENT_TYPES = new Set<String>{
        'checkout.session.completed',
        'customer.subscription.created',
        'invoice.paid',
        'invoice.payment_failed',
        'customer.subscription.deleted'
    };
    private static final String EVENT_TYPE_OTHER = 'Other';

    /** Currencies Stripe bills in whole units - mirrors PayForceStripeAdapter.ZERO_DECIMAL. */
    private static final Set<String> ZERO_DECIMAL = new Set<String>{
        'BIF', 'CLP', 'DJF', 'GNF', 'JPY', 'KMF', 'KRW', 'MGA',
        'PYG', 'RWF', 'UGX', 'VND', 'VUV', 'XAF', 'XOF', 'XPF'
    };

    /**
     * Bulk-safe on the ledger: one dedup query, one insert, however many events arrive together.
     * Each event's own effect (a Recurring_Payment__c/Payment__c/Payment_Link__c write, and possibly
     * one Stripe callout to re-read a subscription's billing period) still runs per event, exactly
     * the logic PayForceRecurringWebhookController used to run inline per HTTP request when this was
     * a second endpoint - moved here unchanged, just now reached through the platform event instead,
     * and now published by PayForceWebhookResourceGuest itself. Subscription/billing events are
     * low-volume by nature, so a batch large enough for that to matter is not the realistic case this
     * needs to optimise for; correctness of the ledger dedup at scale is what matters here.
     */
    public static void handle(List<PayForce_Recurring_Webhook__e> events) {
        if (events == null || events.isEmpty()) {
            return;
        }

        // Last one wins for a repeated id: the same event delivered twice, not two events.
        Map<String, PayForce_Recurring_Webhook__e> byEventId = new Map<String, PayForce_Recurring_Webhook__e>();
        for (PayForce_Recurring_Webhook__e event : events) {
            if (String.isNotBlank(event.Event_Id__c)) {
                byEventId.put(event.Event_Id__c, event);
            }
        }
        for (Webhook_Event__c seen : [
            SELECT External_Event_Id__c FROM Webhook_Event__c WHERE External_Event_Id__c IN :byEventId.keySet()
        ]) {
            byEventId.remove(seen.External_Event_Id__c);
        }
        if (byEventId.isEmpty()) {
            return;
        }

        List<Webhook_Event__c> rows = new List<Webhook_Event__c>();
        for (PayForce_Recurring_Webhook__e event : byEventId.values()) {
            Webhook_Event__c row = new Webhook_Event__c(
                External_Event_Id__c = event.Event_Id__c,
                Event_Type__c = ledgerEventType(event.Event_Type__c),
                Raw_Payload__c = event.Payload__c,
                Received_Date__c = System.now(),
                // Verified against Stripe rather than against a signature - see the endpoint's own header.
                Signature_Valid__c = true,
                Processing_Status__c = 'Received'
            );

            try {
                apply(event, row);
                row.Processing_Status__c = 'Processed';
            } catch (Exception e) {
                row.Processing_Status__c = 'Failed';
                row.Processing_Error__c = truncate(e.getTypeName() + ': ' + e.getMessage(), ERROR_MAX);
            }
            rows.add(row);
        }

        // A unique index losing a race with a simultaneous batch fails here. The other batch
        // recorded it, so this one has nothing left to do.
        for (Database.SaveResult result : Database.insert(rows, false)) {
            if (!result.isSuccess()) {
                System.debug(LoggingLevel.ERROR,
                    'PayForceRecurringWebhookEventHandler could not record an event: ' + result.getErrors()[0].getMessage());
            }
        }
    }

    // ------------------------------------------------------------------ effects

    /**
     * Routes on the verified event's own type. Recognised types are handled below; anything else is
     * left alone - an unrecognised type is not a failure, it is simply not one of the five this
     * subscriber acts on.
     */
    private static void apply(PayForce_Recurring_Webhook__e event, Webhook_Event__c row) {
        Map<String, Object> parsed = parse(event.Payload__c);
        Map<String, Object> eventObject = (parsed == null) ? null : objectOf(parsed);
        if (eventObject == null) {
            return;
        }

        String type = event.Event_Type__c;
        if (type == 'checkout.session.completed') {
            applyCheckoutCompleted(eventObject, event.Merchant_Id__c);
        } else if (type == 'customer.subscription.created') {
            applySubscriptionCreated(eventObject);
        } else if (type == 'invoice.paid') {
            applyInvoicePaid(eventObject, row);
        } else if (type == 'invoice.payment_failed') {
            applyPaymentFailed(eventObject);
        } else if (type == 'customer.subscription.deleted') {
            applySubscriptionDeleted(eventObject);
        }
    }

    /**
     * A subscription Checkout Session finished. Looked up by the session id PayForceRecurringPaymentService
     * stamped on Recurring_Payment__c.Stripe_Checkout_Session_Id__c when the session was created -
     * never by anything in checkout.session.completed's own metadata, so a forged metadata block on
     * a real-but-unrelated event id could not redirect this write to a record it does not belong to.
     */
    private static void applyCheckoutCompleted(Map<String, Object> session, String merchantId) {
        String sessionId = str(session.get('id'));
        String subscriptionId = str(session.get('subscription'));
        String customerId = str(session.get('customer'));
        if (String.isBlank(sessionId) || String.isBlank(subscriptionId)) {
            return;
        }

        List<Recurring_Payment__c> found = [
            SELECT Id
            FROM Recurring_Payment__c
            WHERE Stripe_Checkout_Session_Id__c = :sessionId
            LIMIT 1
        ];
        if (found.isEmpty()) {
            return;
        }

        Recurring_Payment__c recurring = new Recurring_Payment__c(
            Id = found[0].Id,
            Status__c = RECURRING_STATUS_ACTIVE,
            Stripe_Subscription_Id__c = subscriptionId,
            Stripe_Customer_Id__c = customerId,
            Start_Date__c = Date.today()
        );

        // The Session object does not itself carry the billing period, so the freshly-created
        // Subscription is read back for it. A failure here still leaves the subscription Active with
        // its Stripe id recorded - the next invoice.paid corrects the billing date regardless.
        Gateway_Connection__c gateway = gatewayFor(merchantId);
        if (gateway != null) {
            PayForceStripeSubscriptionAdapter.SubscriptionResult sub =
                PayForceStripeSubscriptionAdapter.retrieveSubscription(gateway.Named_Credential_API_Name__c, subscriptionId);
            if (sub.success && sub.currentPeriodEnd != null) {
                recurring.Next_Billing_Date__c = sub.currentPeriodEnd.date();
            }
        }
        update recurring;

        spendLinkFor(sessionId);
    }

    /**
     * A Subscription was created directly via the API - the on-page sibling of applyCheckoutCompleted,
     * for a Community payer who set up billing on GatewayForce's own page (see
     * PayForceRecurringCheckoutController) instead of Stripe's hosted Checkout. Fires immediately on
     * creation, before Stripe knows whether the first invoice will need its own authentication step -
     * so, unlike applyCheckoutCompleted, this does NOT mark the subscription Active. That still waits
     * for invoice.paid below, exactly as it already does for every later renewal; this only makes the
     * record findable by the time that event arrives, and spends the link the payer used.
     *
     * CORRELATED BY THE LINK TOKEN, NOT A SALESFORCE ID
     *   PayForceRecurringCheckoutController never reads Recurring_Payment__c - see its own header -
     *   so it cannot put this record's Id in Stripe's metadata the way a Salesforce-originated write
     *   normally would. metadata[payment_link_token] carries the same Payment_Link__c.Link_Token__c
     *   spendLinkFor already trusts elsewhere, which this execution context - the Automated Process
     *   user, not the Community payer's own - can read without restriction.
     *
     * NEVER FIRES FOR THE HOSTED-CHECKOUT PATH
     *   Stripe raises this event for every Subscription regardless of how it was created, including
     *   one created by checkout.session.completed above - but PayForceStripeSubscriptionAdapter's own
     *   createCheckoutSession never sets payment_link_token in its metadata (it uses
     *   recurring_payment_id/payment_request_id instead), so metadataValue below returns null for
     *   that path and this method quietly does nothing, leaving applyCheckoutCompleted as the only
     *   handler that ever touches those subscriptions.
     */
    private static void applySubscriptionCreated(Map<String, Object> subscription) {
        String subscriptionId = str(subscription.get('id'));
        String customerId = str(subscription.get('customer'));
        String linkToken = metadataValue(subscription, 'payment_link_token');
        if (String.isBlank(subscriptionId) || String.isBlank(linkToken)) {
            return;
        }

        List<Payment_Link__c> links = [
            SELECT Payment_Request__c FROM Payment_Link__c WHERE Link_Token__c = :linkToken LIMIT 1
        ];
        if (links.isEmpty() || links[0].Payment_Request__c == null) {
            return;
        }

        List<Recurring_Payment__c> found = [
            SELECT Id FROM Recurring_Payment__c WHERE Payment_Request__c = :links[0].Payment_Request__c LIMIT 1
        ];
        if (found.isEmpty()) {
            return;
        }

        update new Recurring_Payment__c(
            Id = found[0].Id,
            Stripe_Subscription_Id__c = subscriptionId,
            Stripe_Customer_Id__c = customerId
        );

        spendLinkFor(linkToken);
    }

    /**
     * A billing cycle was charged. Looked up by the subscription id Stripe itself put on the invoice,
     * matched against Stripe_Subscription_Id__c.
     *
     * IDEMPOTENCY, TWICE OVER
     *   The dedup check in handle() already stops a redelivered event from reaching this method a
     *   second time, but invoice.paid also fires for the invoice that Checkout itself settles, and
     *   could in principle be redelivered under a different Stripe event id for the same invoice. The
     *   external-id uniqueness on Payment__c.Stripe_Invoice_Id__c is the second, storage-level guard:
     *   a duplicate insert loses the unique-index race and is caught rather than propagated.
     */
    private static void applyInvoicePaid(Map<String, Object> invoice, Webhook_Event__c row) {
        String subscriptionId = subscriptionIdFrom(invoice);
        String invoiceId = str(invoice.get('id'));
        if (String.isBlank(subscriptionId) || String.isBlank(invoiceId)) {
            return;
        }

        List<Payment__c> alreadyRecorded = [
            SELECT Id FROM Payment__c WHERE Stripe_Invoice_Id__c = :invoiceId LIMIT 1
        ];
        if (!alreadyRecorded.isEmpty()) {
            return;
        }

        List<Recurring_Payment__c> found = [
            SELECT Id, Merchant__c, Amount__c, Currency__c, Payment_Request__c,
                   Payment_Request__r.Related_Record_Id__c
            FROM Recurring_Payment__c
            WHERE Stripe_Subscription_Id__c = :subscriptionId
            LIMIT 1
        ];
        if (found.isEmpty()) {
            return;
        }
        Recurring_Payment__c recurring = found[0];

        Decimal amount = amountPaidOf(invoice, recurring);

        Payment__c payment = new Payment__c(
            Merchant__c = recurring.Merchant__c,
            Recurring_Payment__c = recurring.Id,
            // The link this subscription was set up from - every renewal after the first is stamped
            // with it too, not just the one that started the subscription. Without it, a Community
            // payer's own "My Payments" (PayForceMyPaymentsController.myPaymentIds, which finds a
            // payment only through Payment__c.Payment_Link__r.Payment_Request__r.Recipient_Email__c)
            // has no path to this record at all - it is invisible to the very payer who paid it,
            // though still findable on the merchant's own Transactions list, which does not need
            // this field. Proven against a real renewal that landed with this blank.
            Payment_Link__c = linkFor(recurring.Payment_Request__c),
            // Carried over from the request the subscription was originally raised against, so
            // PayForceMappingUpdateHandler's existing capture trigger - already the one place every
            // other Captured payment decrements a mapped record's amount field from - picks up every
            // renewal cycle too, not only the first payment. Null when the subscription was raised
            // with no source record at all (a plain recurring link, nothing mapped), which is a
            // normal case, not a failure - the decrement simply has nothing to apply to.
            Related_Record_Id__c = (recurring.Payment_Request__r == null)
                ? null : recurring.Payment_Request__r.Related_Record_Id__c,
            Amount__c = amount,
            Currency__c = recurring.Currency__c,
            Status__c = PAYMENT_STATUS_CAPTURED,
            Payment_Type__c = PAYMENT_TYPE_RECURRING,
            // Not a card/ACH/wallet choice the payer made at this moment - Stripe is auto-billing an
            // instrument authorised once, cycles ago - so the Method column shows what actually
            // happened here rather than a guess at which underlying instrument Stripe reused.
            Payment_Method_Type__c = PAYMENT_METHOD_RECURRING,
            // Auto, not Manual: Stripe has already taken the money by the time invoice.paid fires -
            // there is no separate capture step for GatewayForce to perform, exactly the reasoning
            // PayForceCashPaymentService uses for its own Auto-captured payments.
            Capture_Type__c = CAPTURE_TYPE_AUTO,
            // The closest deployed Initiation_Channel__c value: every subscription starts from the
            // Stripe Checkout link PayForceRecurringPaymentService emails out, and each later cycle
            // is Stripe auto-billing off the instrument authorised through that same link.
            Initiation_Channel__c = INITIATION_CHANNEL_PAYMENT_LINK,
            Processed_Date__c = System.now(),
            Stripe_Invoice_Id__c = invoiceId,
            Gateway_Transaction_Token__c = truncate(subscriptionId, TRANSACTION_TOKEN_MAX)
        );

        try {
            insert payment;
        } catch (DmlException e) {
            // Lost a race with another delivery of an equivalent invoice - it already recorded this
            // cycle, so there is nothing left for this one to do.
            return;
        }
        row.Payment__c = payment.Id;

        Recurring_Payment__c toUpdate = new Recurring_Payment__c(Id = recurring.Id, Status__c = RECURRING_STATUS_ACTIVE);
        Object periodEnd = invoice.get('period_end');
        if (periodEnd != null) {
            toUpdate.Next_Billing_Date__c = Datetime.newInstance(Long.valueOf(String.valueOf(periodEnd)) * 1000).date();
        }
        update toUpdate;
    }

    /** A scheduled charge failed. The subscription is left as Stripe left it - still open to retry. */
    private static void applyPaymentFailed(Map<String, Object> invoice) {
        String subscriptionId = subscriptionIdFrom(invoice);
        if (String.isBlank(subscriptionId)) {
            return;
        }
        List<Recurring_Payment__c> found = [
            SELECT Id FROM Recurring_Payment__c WHERE Stripe_Subscription_Id__c = :subscriptionId LIMIT 1
        ];
        if (found.isEmpty()) {
            return;
        }
        update new Recurring_Payment__c(Id = found[0].Id, Status__c = RECURRING_STATUS_PAST_DUE);
    }

    /** Stripe itself ended the subscription - exhausted retries, or cancelled from the Stripe dashboard. */
    private static void applySubscriptionDeleted(Map<String, Object> subscription) {
        String subscriptionId = str(subscription.get('id'));
        if (String.isBlank(subscriptionId)) {
            return;
        }
        List<Recurring_Payment__c> found = [
            SELECT Id FROM Recurring_Payment__c WHERE Stripe_Subscription_Id__c = :subscriptionId LIMIT 1
        ];
        if (found.isEmpty()) {
            return;
        }
        update new Recurring_Payment__c(
            Id = found[0].Id, Status__c = RECURRING_STATUS_CANCELLED, Cancelled_Date__c = Date.today()
        );
    }

    /**
     * Marks the Payment_Link__c the payer used as spent, once Stripe confirms the subscription
     * actually started.
     *
     * WHY THE LINK AND NOT JUST THE SUBSCRIPTION
     *   A Community payer cannot see Recurring_Payment__c - nothing shares it to a Customer Community
     *   licence - so the checkout's own guard against a second visit has to live where the payer can
     *   see it. Spending the link puts it there, in the field
     *   PayForceCheckoutController.invalidReasonFor already checks: a second visit is refused with
     *   "This payment link has already been used" before the pay button is ever rendered.
     *
     *   Swallowed on failure, deliberately. The subscription is live and recorded by this point; a
     *   link left unspent is a stale button, not a lost payment, and throwing here would fail the
     *   whole event and have it retried needlessly.
     */
    private static void spendLinkFor(String sessionId) {
        try {
            List<Payment_Link__c> links = [
                SELECT Id, Use_Count__c, Max_Allowed_Uses__c
                FROM Payment_Link__c
                WHERE Link_Token__c = :sessionId
                LIMIT 1
            ];
            if (links.isEmpty()) {
                return;
            }
            Decimal allowed = (links[0].Max_Allowed_Uses__c == null) ? 1 : links[0].Max_Allowed_Uses__c;
            update new Payment_Link__c(Id = links[0].Id, Use_Count__c = allowed);
        } catch (Exception e) {
            System.debug(
                LoggingLevel.ERROR,
                'PayForceRecurringWebhookEventHandler.spendLinkFor could not spend the link - ' +
                    e.getTypeName() + ': ' + e.getMessage()
            );
        }
    }

    /**
     * The Payment_Link__c a subscription was set up from, off the Payment_Request__c both it and
     * every Recurring_Payment__c share - the same relationship applySubscriptionCreated already
     * reads in the other direction (link -> request). Null, never thrown, when the request has no
     * link at all (a merchant-only recurring charge with nothing ever sent to a payer) or has more
     * than one; this is a display convenience for the payer's own "My Payments", not something a
     * missing or ambiguous link should ever fail the payment over.
     */
    private static Id linkFor(Id paymentRequestId) {
        if (paymentRequestId == null) {
            return null;
        }
        List<Payment_Link__c> links = [
            SELECT Id FROM Payment_Link__c WHERE Payment_Request__c = :paymentRequestId LIMIT 1
        ];
        return links.isEmpty() ? null : links[0].Id;
    }

    // ------------------------------------------------------------------ money

    /** The invoice's own amount_paid when Stripe sent one, in the currency's major unit; otherwise the standing amount. */
    private static Decimal amountPaidOf(Map<String, Object> invoice, Recurring_Payment__c recurring) {
        Object raw = invoice.get('amount_paid');
        if (raw == null) {
            return recurring.Amount__c;
        }
        Long minor;
        try {
            minor = Long.valueOf(String.valueOf(raw));
        } catch (Exception e) {
            return recurring.Amount__c;
        }
        String code = String.isBlank(recurring.Currency__c) ? 'USD' : recurring.Currency__c.toUpperCase();
        if (ZERO_DECIMAL.contains(code)) {
            return Decimal.valueOf(minor);
        }
        return Decimal.valueOf(minor).divide(100, 2, System.RoundingMode.HALF_UP);
    }

    // ------------------------------------------------------------------ gateway

    /** Re-resolved per event rather than carried on the event itself - a callout answers to a Named
     *  Credential, not to anything the guest-context endpoint could safely hand over. Null, not
     *  thrown, when the merchant id is missing or no longer has an active connection: the write this
     *  gateway would have supported (the billing-period read in applyCheckoutCompleted) is optional. */
    private static Gateway_Connection__c gatewayFor(String merchantId) {
        if (String.isBlank(merchantId)) {
            return null;
        }
        try {
            return PayForceGatewayService.resolveActiveGateway(Id.valueOf(merchantId));
        } catch (Exception e) {
            return null;
        }
    }

    // ------------------------------------------------------------------ payload reading

    private static Map<String, Object> parse(String body) {
        if (String.isBlank(body)) {
            return null;
        }
        try {
            Object parsed = JSON.deserializeUntyped(body);
            return (parsed instanceof Map<String, Object>) ? (Map<String, Object>) parsed : null;
        } catch (Exception e) {
            return null;
        }
    }

    private static Map<String, Object> objectOf(Map<String, Object> event) {
        Object data = event.get('data');
        if (!(data instanceof Map<String, Object>)) {
            return null;
        }
        Object eventObject = ((Map<String, Object>) data).get('object');
        return (eventObject instanceof Map<String, Object>) ? (Map<String, Object>) eventObject : null;
    }

    /** metadata is a flat string map on every Stripe object this class reads; null when absent. */
    private static String metadataValue(Map<String, Object> obj, String key) {
        Object metadata = obj.get('metadata');
        return (metadata instanceof Map<String, Object>) ? str(((Map<String, Object>) metadata).get(key)) : null;
    }

    /**
     * An Invoice's subscription id. Stripe moved this off the top-level `subscription` field into
     * `parent.subscription_details.subscription` on this account's current API version
     * (2026-07-29.dahlia, confirmed off a real invoice.paid delivery's own Raw_Payload__c) - the
     * same kind of reshaping createSubscription's confirmation_secret fallback already handles for
     * the Subscription object. The old field is tried first so this keeps working if the account's
     * API version ever moves back or a differently-versioned webhook still sends the old shape.
     */
    private static String subscriptionIdFrom(Map<String, Object> invoice) {
        String direct = str(invoice.get('subscription'));
        if (String.isNotBlank(direct)) {
            return direct;
        }
        Object parent = invoice.get('parent');
        if (!(parent instanceof Map<String, Object>)) {
            return null;
        }
        Object details = ((Map<String, Object>) parent).get('subscription_details');
        if (!(details instanceof Map<String, Object>)) {
            return null;
        }
        return str(((Map<String, Object>) details).get('subscription'));
    }

    // ------------------------------------------------------------------ plumbing

    /** See LEDGER_EVENT_TYPES' own comment on why anything outside that five lands on "Other". */
    private static String ledgerEventType(String stripeType) {
        return LEDGER_EVENT_TYPES.contains(stripeType) ? stripeType : EVENT_TYPE_OTHER;
    }

    private static String str(Object value) {
        return (value == null) ? null : String.valueOf(value);
    }

    private static String truncate(String value, Integer maxLength) {
        if (value == null || value.length() <= maxLength) {
            return value;
        }
        return value.substring(0, maxLength);
    }
}
