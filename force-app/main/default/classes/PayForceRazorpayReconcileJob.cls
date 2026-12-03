/**
 * PayForceRazorpayReconcileJob
 * ----------------------------
 * Records a Razorpay payment the payer's browser never reported - one a webhook announced instead. See
 * PayForceRazorpayWebhookHandler for why this exists and why it runs a few minutes after the webhook.
 *
 * WHY A QUEUEABLE
 *   Recording needs callouts to Razorpay (the order, to find which link it was opened for; the payment, to prove
 *   its amount and status) and the webhook router must answer promptly. A delayed Queueable does both, and the delay
 *   is what keeps this from racing the payer's own confirm call.
 *
 * WHAT MAKES IT SAFE TO RECORD FROM A WEBHOOK
 *   The webhook's HMAC proved Razorpay sent the news; it does not prove the news is about THIS app's money. So the
 *   same facts checkout checks are asked of Razorpay's API: the order's receipt is a link of this merchant, the order
 *   holds that link's amount and currency, and the payment belongs to that order for that amount and is captured (or
 *   is captured here if Razorpay only held it). An order that was not opened by this app has no receipt that names a
 *   link, and is left alone.
 *
 * AT MOST ONCE
 *   The payment is looked up again immediately before it is written, and the write is skipped if checkout got there
 *   first. The link is only spent if it is still open: the payer's money is recorded either way, but a second payment
 *   must not push a spent link's use count past what it allows.
 *
 * SHARING
 *   without sharing and run as whoever enqueued it - the site Guest User, via the webhook router. That user can
 *   create a Payment__c and read the records used here (the same grants guest checkout relies on) but cannot edit
 *   a link or request, which is why the link is spent through PayForce_Settlement__e like everywhere else.
 */
public without sharing class PayForceRazorpayReconcileJob implements Queueable, Database.AllowsCallouts {

    /** How long after the webhook. Long enough for the payer's own confirm to have finished and recorded. */
    @TestVisible
    private static final Integer FIRST_DELAY_MINUTES = 2;
    /** How long to wait before asking Razorpay again when it could not be reached. */
    @TestVisible
    private static final Integer RETRY_DELAY_MINUTES = 5;
    @TestVisible
    private static final Integer MAX_ATTEMPTS = 3;

    private static final String PAYMENT_STATUS_CAPTURED = 'Captured';
    private static final String CAPTURE_TYPE_AUTO = 'Auto';
    private static final String INITIATION_CHANNEL_PAYMENT_LINK = 'Payment Link';
    private static final String PAYMENT_TYPE_GENERATE_LINK = 'Generate Link';
    private static final String AUDIT_EVENT_PAYMENT_PROCESSED = 'Payment Processed';
    private static final Integer TRANSACTION_TOKEN_MAX_LENGTH = 255;
    private static final Set<String> PAYMENT_METHOD_TYPES = new Set<String>{
        'Credit Card', 'Debit Card', 'UPI', 'Net Banking', 'Wallet', 'Pay Later'
    };

    /** What a reconcile pass came to. A string constant per outcome so a test can assert on it. */
    public static final String RECORDED = 'RECORDED';
    public static final String ALREADY_RECORDED = 'ALREADY_RECORDED';
    public static final String NOT_OURS = 'NOT_OURS';
    public static final String NOT_PAID = 'NOT_PAID';
    public static final String RETRY = 'RETRY';

    private final Id merchantId;
    private final Id connectionId;
    private final String orderId;
    private final String paymentId;
    private final Integer attempt;

    public PayForceRazorpayReconcileJob(Id merchantId, Id connectionId, String orderId, String paymentId, Integer attempt) {
        this.merchantId = merchantId;
        this.connectionId = connectionId;
        this.orderId = orderId;
        this.paymentId = paymentId;
        this.attempt = attempt;
    }

    /** Called by the webhook handler. Ids arrive as text from the verified body. */
    public static void enqueue(String merchantId, String connectionId, String orderId, String paymentId) {
        System.enqueueJob(
            new PayForceRazorpayReconcileJob(
                (Id) merchantId, String.isBlank(connectionId) ? null : (Id) connectionId, orderId, paymentId, 1
            ),
            FIRST_DELAY_MINUTES
        );
    }

    public void execute(QueueableContext context) {
        String outcome = reconcile(merchantId, connectionId, orderId, paymentId);
        if (outcome == RETRY && attempt < MAX_ATTEMPTS) {
            System.enqueueJob(
                new PayForceRazorpayReconcileJob(merchantId, connectionId, orderId, paymentId, attempt + 1),
                RETRY_DELAY_MINUTES
            );
        }
    }

    // ================================================================================
    // THE WORK
    // ================================================================================

    /** One pass. Public so tests can run it without a queue; returns one of the outcome constants above. */
    public static String reconcile(Id merchantId, Id connectionId, String orderId, String paymentId) {
        if (alreadyRecorded(merchantId, paymentId)) {
            return ALREADY_RECORDED;
        }

        Gateway_Connection__c gateway = connectionFor(merchantId, connectionId);
        if (gateway == null) {
            return NOT_OURS;
        }

        // The order names the link it was opened for, in its receipt.
        PayForceRazorpayAdapter.OrderInfo order = PayForceRazorpayAdapter.fetchOrder(gateway, orderId);
        if (!order.found) {
            return RETRY;
        }
        Payment_Link__c link = String.isBlank(order.receipt) ? null : linkFor(merchantId, order.receipt);
        if (link == null || link.Payment_Request__r == null || link.Payment_Request__r.Amount__c == null) {
            return NOT_OURS;
        }

        String currencyCode = currencyFor(link);
        PayForceGatewayService.AuthResult verified = PayForceRazorpayAdapter.confirmFromWebhook(
            gateway, orderId, paymentId, link.Payment_Request__r.Amount__c, currencyCode, link.Name
        );
        if (verified.success != true) {
            if (verified.responseCode == 'REQUEST_FAILED') {
                return RETRY;
            }
            // Razorpay answered, and it is not a captured payment of this link: failed, still created, or someone
            // else's order. Nothing to record.
            return String.isBlank(verified.transactionToken) ? NOT_OURS : NOT_PAID;
        }

        // The callouts are done; look once more, because checkout may have recorded it while they ran.
        if (alreadyRecorded(merchantId, paymentId)) {
            return ALREADY_RECORDED;
        }
        record(link, gateway, verified, currencyCode);
        return RECORDED;
    }

    private static void record(
        Payment_Link__c link, Gateway_Connection__c gateway, PayForceGatewayService.AuthResult verified, String currencyCode
    ) {
        Decimal amount = link.Payment_Request__r.Amount__c;
        String methodType = PAYMENT_METHOD_TYPES.contains(verified.paymentMethodLabel) ? verified.paymentMethodLabel : 'Credit Card';

        Payment__c payment = new Payment__c(
            Status__c = PAYMENT_STATUS_CAPTURED,
            Capture_Type__c = CAPTURE_TYPE_AUTO,
            Amount__c = amount,
            Merchant__c = link.Merchant__c,
            Gateway_Connection__c = gateway.Id,
            Initiation_Channel__c = INITIATION_CHANNEL_PAYMENT_LINK,
            Payment_Method_Type__c = methodType,
            Processed_Date__c = System.now(),
            Payment_Type__c = PAYMENT_TYPE_GENERATE_LINK,
            Payment_Link__c = link.Id,
            Related_Record_Id__c = link.Payment_Request__r.Related_Record_Id__c,
            Gateway_Transaction_Token__c = truncate(verified.transactionToken, TRANSACTION_TOKEN_MAX_LENGTH)
        );
        if (isSupportedPaymentCurrency(currencyCode)) {
            payment.Currency__c = currencyCode;
        }
        insert payment;

        // Spend the link only if it can still be spent - see the class header. The payment is recorded either way.
        Boolean linkOpen = link.Status__c == 'Active'
            && (link.Max_Allowed_Uses__c == null || (link.Use_Count__c == null ? 0 : link.Use_Count__c) < link.Max_Allowed_Uses__c);
        if (linkOpen) {
            Database.SaveResult published = EventBus.publish(
                new PayForce_Settlement__e(Payment_Link_Id__c = link.Id, Payment_Id__c = payment.Id)
            );
            if (!published.isSuccess()) {
                System.debug(
                    LoggingLevel.ERROR,
                    'Could not publish the settlement for payment link ' + link.Id + ': ' + published.getErrors()[0].getMessage() +
                        ' The payment is recorded; the link use count and request status are not.'
                );
            }
        }

        PayForceAuditLogger.log(
            AUDIT_EVENT_PAYMENT_PROCESSED,
            payment.Id,
            'Payment__c',
            'Razorpay payment recovered from a webhook: ' + currencyCode + ' ' + String.valueOf(amount) + ' on payment link ' +
                link.Name + ' through ' + gateway.Name + '. The payer\'s browser never reported it back. ' +
                'Gateway transaction token: ' + verified.transactionToken + '.' +
                (linkOpen ? '' : ' The link was already spent, so it was not spent again.')
        );
    }

    // ================================================================================
    // LOOKUPS
    // ================================================================================

    private static Boolean alreadyRecorded(Id merchantId, String paymentId) {
        return ![
            SELECT Id FROM Payment__c WHERE Merchant__c = :merchantId AND Gateway_Transaction_Token__c = :paymentId LIMIT 1
        ].isEmpty();
    }

    /** The Razorpay connection that verified the delivery, falling back to the merchant's active Razorpay one. */
    private static Gateway_Connection__c connectionFor(Id merchantId, Id connectionId) {
        List<Gateway_Connection__c> rows;
        if (connectionId != null) {
            rows = [
                SELECT Id, Name, Merchant__c, Gateway_Name__c, Named_Credential_API_Name__c,
                       Publishable_Key__c, Razorpay_Key_Secret__c
                FROM Gateway_Connection__c
                WHERE Id = :connectionId AND Merchant__c = :merchantId
                  AND Gateway_Name__c = :PayForceRazorpayAdapter.GATEWAY_NAME
                LIMIT 1
            ];
        } else {
            rows = [
                SELECT Id, Name, Merchant__c, Gateway_Name__c, Named_Credential_API_Name__c,
                       Publishable_Key__c, Razorpay_Key_Secret__c
                FROM Gateway_Connection__c
                WHERE Merchant__c = :merchantId AND Is_Active__c = TRUE
                  AND Gateway_Name__c = :PayForceRazorpayAdapter.GATEWAY_NAME
                ORDER BY LastModifiedDate DESC
                LIMIT 1
            ];
        }
        return rows.isEmpty() ? null : rows[0];
    }

    private static Payment_Link__c linkFor(Id merchantId, String receipt) {
        List<Payment_Link__c> rows = [
            SELECT Id, Name, Status__c, Use_Count__c, Max_Allowed_Uses__c, Merchant__c,
                   Merchant__r.Default_Currency__c,
                   Payment_Request__r.Amount__c, Payment_Request__r.Related_Record_Id__c
            FROM Payment_Link__c
            WHERE Name = :receipt AND Merchant__c = :merchantId
            LIMIT 1
        ];
        return rows.isEmpty() ? null : rows[0];
    }

    /** The merchant's default currency, falling back to USD - the rule both checkout controllers use. */
    private static String currencyFor(Payment_Link__c link) {
        String merchantCurrency = link.Merchant__r == null ? null : link.Merchant__r.Default_Currency__c;
        return String.isBlank(merchantCurrency) ? 'USD' : merchantCurrency.trim().toUpperCase();
    }

    private static Set<String> paymentCurrencyValues;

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
        if (value == null || value.length() <= maxLength) {
            return value;
        }
        return value.substring(0, maxLength);
    }
}
