/**
 * PayForceNotificationService
 * ---------------------------
 * Every outbound message GatewayForce sends to a person: in-app rows, email, and (once a provider is
 * wired up) SMS. One Notification__c row is written for every notification regardless of channel,
 * so the platform always has a record of what it told whom, even when delivery failed.
 *
 * RESILIENCE IS THE POINT OF THIS CLASS
 *   A notification is never worth losing a payment over. Every public entry point swallows its own
 *   failures and records them on the Notification__c row rather than throwing, so a bounced address
 *   or a mail-capacity limit can never roll back the authorisation, refund or reconciliation that
 *   triggered it. Callers still wrap these in try/catch as a second line of defence.
 *
 * SMS
 *   No SMS provider is configured in this org. An SMS notification writes its Notification__c row
 *   with Delivered__c false and returns cleanly, so the request is captured and can be replayed once
 *   a provider exists. It does not silently pretend to have sent.
 *
 * BULK POSTURE
 *   The notify* wrappers each take a single record id because they are called from single-record
 *   user actions. They collect their rows and issue one insert and at most one email send. Nothing
 *   here queries, inserts or sends from inside a loop.
 *
 * PRIVACY
 *   Notification bodies carry a payment reference and an amount. They never carry a card number, a
 *   gateway token, a signing secret or a raw gateway response.
 *
 * Field API names and picklist values were read from objects/Notification__c/fields/.
 * Event_Type__c: Payment Success, Payment Failed, Refund Processed, Issue Raised, Issue Resolved,
 *                Settlement Mismatch, Chargeback Filed, Payment Request Sent
 * Channel__c:    In-App, Email, SMS
 */
public with sharing class PayForceNotificationService {
    public static final String CHANNEL_IN_APP = 'In-App';
    public static final String CHANNEL_EMAIL = 'Email';
    public static final String CHANNEL_SMS = 'SMS';

    public static final String EVT_PAYMENT_SUCCESS = 'Payment Success';
    public static final String EVT_PAYMENT_FAILED = 'Payment Failed';
    public static final String EVT_REFUND_PROCESSED = 'Refund Processed';
    public static final String EVT_ISSUE_RAISED = 'Issue Raised';
    public static final String EVT_ISSUE_RESOLVED = 'Issue Resolved';
    public static final String EVT_SETTLEMENT_MISMATCH = 'Settlement Mismatch';
    public static final String EVT_CHARGEBACK_FILED = 'Chargeback Filed';
    public static final String EVT_REQUEST_SENT = 'Payment Request Sent';

    private static final Set<String> VALID_EVENTS = new Set<String>{
        EVT_PAYMENT_SUCCESS,
        EVT_PAYMENT_FAILED,
        EVT_REFUND_PROCESSED,
        EVT_ISSUE_RAISED,
        EVT_ISSUE_RESOLVED,
        EVT_SETTLEMENT_MISMATCH,
        EVT_CHARGEBACK_FILED,
        EVT_REQUEST_SENT
    };

    private static final Set<String> VALID_CHANNELS = new Set<String>{
        CHANNEL_IN_APP,
        CHANNEL_EMAIL,
        CHANNEL_SMS
    };

    /** Related_Record__c on Notification__c is Text(18), so ids are stored as their string form. */
    private static final Integer RELATED_RECORD_LENGTH = 18;

    // ------------------------------------------------------------------ core

    /**
     * Records one notification and, for the Email channel with a real address, sends it.
     * Returns the inserted Notification__c, or null when the request was unusable — an unknown event
     * type or channel is a programming error on the caller's side and is logged, not thrown, because
     * a bad notification must not take the business transaction down with it.
     */
    public static Notification__c notify(
        String eventType,
        Id recipientPlatformUserId,
        String recipientEmail,
        String channel,
        Id relatedRecordId,
        String body
    ) {
        String resolvedChannel = String.isBlank(channel) ? CHANNEL_IN_APP : channel.trim();

        if (!VALID_EVENTS.contains(eventType)) {
            System.debug(LoggingLevel.WARN, 'PayForceNotificationService: unknown event type ' + eventType);
            return null;
        }
        if (!VALID_CHANNELS.contains(resolvedChannel)) {
            System.debug(LoggingLevel.WARN, 'PayForceNotificationService: unknown channel ' + resolvedChannel);
            return null;
        }

        Notification__c row = new Notification__c(
            Event_Type__c = eventType,
            Channel__c = resolvedChannel,
            Recipient__c = recipientPlatformUserId,
            Recipient_Email__c = String.isBlank(recipientEmail) ? null : recipientEmail.trim(),
            Related_Record__c = relatedRecordId == null
                ? null
                : String.valueOf(relatedRecordId).left(RELATED_RECORD_LENGTH),
            Delivered__c = false
        );

        // An in-app notification is delivered the moment the row exists - there is nothing to send.
        if (resolvedChannel == CHANNEL_IN_APP) {
            row.Delivered__c = true;
            row.Delivered_Date__c = System.now();
        }

        try {
            insert row;
        } catch (Exception e) {
            System.debug(
                LoggingLevel.ERROR,
                'PayForceNotificationService could not record a ' + eventType + ' notification - ' +
                e.getTypeName() + ': ' + e.getMessage()
            );
            return null;
        }

        if (resolvedChannel == CHANNEL_EMAIL && String.isNotBlank(row.Recipient_Email__c)) {
            deliverByEmail(row, eventType, body);
        }

        return row;
    }

    /**
     * Sends one email and stamps the outcome back onto the row. Never throws: a mail failure is
     * recorded as an undelivered notification, which is the honest state, rather than being escalated
     * into the caller's transaction.
     */
    private static void deliverByEmail(Notification__c row, String subjectHint, String body) {
        try {
            Messaging.SingleEmailMessage mail = new Messaging.SingleEmailMessage();
            mail.setToAddresses(new List<String>{ row.Recipient_Email__c });
            mail.setSubject('GatewayForce: ' + subjectHint);
            mail.setPlainTextBody(String.isBlank(body) ? subjectHint : body);
            mail.setSaveAsActivity(false);

            List<Messaging.SendEmailResult> results = Messaging.sendEmail(
                new List<Messaging.SingleEmailMessage>{ mail },
                false
            );

            Boolean sent = !results.isEmpty() && results[0].isSuccess();
            row.Delivered__c = sent;
            row.Delivered_Date__c = sent ? System.now() : null;
            update row;
        } catch (Exception e) {
            System.debug(
                LoggingLevel.WARN,
                'PayForceNotificationService recorded notification ' + row.Id +
                ' but email delivery failed - ' + e.getTypeName() + ': ' + e.getMessage()
            );
            // The row already exists with Delivered__c false, which is the state we want to keep.
        }
    }

    // ------------------------------------------------------------------ convenience wrappers

    public static Notification__c notifyPaymentSucceeded(Id paymentId) {
        List<Payment__c> payments = [
            SELECT Id, Name, Amount__c, Currency__c, Merchant__r.Primary_Contact_Email__c
            FROM Payment__c
            WHERE Id = :paymentId
            LIMIT 1
        ];
        if (payments.isEmpty()) {
            return null;
        }
        Payment__c p = payments[0];
        return notify(
            EVT_PAYMENT_SUCCESS,
            null,
            p.Merchant__r == null ? null : p.Merchant__r.Primary_Contact_Email__c,
            CHANNEL_EMAIL,
            p.Id,
            'Payment ' + p.Name + ' for ' + formatAmount(p.Amount__c, p.Currency__c) + ' was processed successfully.'
        );
    }

    public static Notification__c notifyPaymentFailed(Id paymentId) {
        List<Payment__c> payments = [
            SELECT Id, Name, Amount__c, Currency__c, Gateway_Response_Code__c,
                   Merchant__r.Primary_Contact_Email__c
            FROM Payment__c
            WHERE Id = :paymentId
            LIMIT 1
        ];
        if (payments.isEmpty()) {
            return null;
        }
        Payment__c p = payments[0];
        // The response code is a short gateway status, safe to show. The raw error body is not.
        String code = String.isBlank(p.Gateway_Response_Code__c) ? 'no code returned' : p.Gateway_Response_Code__c;
        return notify(
            EVT_PAYMENT_FAILED,
            null,
            p.Merchant__r == null ? null : p.Merchant__r.Primary_Contact_Email__c,
            CHANNEL_EMAIL,
            p.Id,
            'Payment ' + p.Name + ' for ' + formatAmount(p.Amount__c, p.Currency__c) +
                ' could not be processed (' + code + ').'
        );
    }

    public static Notification__c notifyRefundProcessed(Id refundId) {
        List<Refund__c> refunds = [
            SELECT Id, Name, Refund_Amount__c, Payment__r.Name, Payment__r.Currency__c,
                   Payment__r.Merchant__r.Primary_Contact_Email__c
            FROM Refund__c
            WHERE Id = :refundId
            LIMIT 1
        ];
        if (refunds.isEmpty()) {
            return null;
        }
        Refund__c r = refunds[0];
        String currencyCode = (r.Payment__r == null) ? null : r.Payment__r.Currency__c;
        String email = (r.Payment__r == null || r.Payment__r.Merchant__r == null)
            ? null
            : r.Payment__r.Merchant__r.Primary_Contact_Email__c;
        return notify(
            EVT_REFUND_PROCESSED,
            null,
            email,
            CHANNEL_EMAIL,
            r.Id,
            'Refund ' + r.Name + ' of ' + formatAmount(r.Refund_Amount__c, currencyCode) +
                ' has been returned against payment ' + (r.Payment__r == null ? '' : r.Payment__r.Name) + '.'
        );
    }

    public static Notification__c notifyIssueRaised(Id caseId) {
        Case c = loadCase(caseId);
        if (c == null) {
            return null;
        }
        return notify(
            EVT_ISSUE_RAISED,
            null,
            c.SuppliedEmail,
            CHANNEL_EMAIL,
            c.Id,
            'We have logged your issue as case ' + c.CaseNumber + '. Our team will follow up shortly.'
        );
    }

    public static Notification__c notifyIssueResolved(Id caseId) {
        Case c = loadCase(caseId);
        if (c == null) {
            return null;
        }
        return notify(
            EVT_ISSUE_RESOLVED,
            null,
            c.SuppliedEmail,
            CHANNEL_EMAIL,
            c.Id,
            'Case ' + c.CaseNumber + ' has been resolved. ' +
                (String.isBlank(c.Description) ? '' : 'Reference: ' + c.Subject)
        );
    }

    public static Notification__c notifySettlementMismatch(Id batchId) {
        List<Settlement_Batch__c> batches = [
            SELECT Id, Name, Batch_Date__c, Expected_Amount__c, Deposited_Amount__c,
                   Merchant__r.Primary_Contact_Email__c
            FROM Settlement_Batch__c
            WHERE Id = :batchId
            LIMIT 1
        ];
        if (batches.isEmpty()) {
            return null;
        }
        Settlement_Batch__c b = batches[0];
        return notify(
            EVT_SETTLEMENT_MISMATCH,
            null,
            b.Merchant__r == null ? null : b.Merchant__r.Primary_Contact_Email__c,
            CHANNEL_EMAIL,
            b.Id,
            'Settlement batch ' + b.Name + ' for ' + String.valueOf(b.Batch_Date__c) +
                ' did not reconcile. Expected ' + String.valueOf(b.Expected_Amount__c) +
                ', deposited ' + String.valueOf(b.Deposited_Amount__c) + '.'
        );
    }

    // ------------------------------------------------------------------ helpers

    private static Case loadCase(Id caseId) {
        List<Case> cases = [
            SELECT Id, CaseNumber, Subject, Description, SuppliedEmail, ContactEmail
            FROM Case
            WHERE Id = :caseId
            LIMIT 1
        ];
        if (cases.isEmpty()) {
            return null;
        }
        Case c = cases[0];
        // SuppliedEmail is what a guest payer gives us; ContactEmail covers the authenticated route.
        if (String.isBlank(c.SuppliedEmail) && String.isNotBlank(c.ContactEmail)) {
            c.SuppliedEmail = c.ContactEmail;
        }
        return c;
    }

    private static String formatAmount(Decimal amount, String currencyCode) {
        if (amount == null) {
            return 'an unknown amount';
        }
        String code = String.isBlank(currencyCode) ? 'USD' : currencyCode;
        return code + ' ' + amount.setScale(2, System.RoundingMode.HALF_UP).format();
    }
}