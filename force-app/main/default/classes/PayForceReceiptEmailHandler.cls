/**
 * PayForceReceiptEmailHandler
 * =============================
 * Emails the payer a receipt for a captured Payment__c - reference, amount, date, method,
 * transaction id, merchant name and status - as both the plain-text body and, when
 * PayForceReceiptPdf.page can be rendered (see receiptPdfAttachment), a PDF attachment carrying the
 * same facts.
 *
 * WHY THIS IS NOT DONE IN PayForceCapturedPaymentTriggerHandler DIRECTLY
 *   Resolving the payer's address means reading Payment__c through Payment_Link__c/Payment_Request__c
 *   or Recurring_Payment__c, and PayForceCapturedPaymentTriggerHandler fires as whichever user
 *   actually performed the capturing DML - Guest included, one of the seven paths its own header
 *   names, not an edge case. A first version of this feature queried straight from there and worked
 *   perfectly for every internally-run test, then silently sent nothing for a real Guest-originated
 *   payment: proven directly against this org with a with-sharing probe run as the real Site Guest
 *   User, which returned zero rows for a payment that same query found immediately as the Community
 *   test user. THE ASYMMETRY THAT CAUSED IT: a blocked DML throws, so the mapping-update feature two
 *   methods over can try the write directly and fall back to PayForce_Mapping_Update__e only if that
 *   throws. A blocked SELECT does not throw - it just returns fewer rows - so there is no exception
 *   for a try/catch-and-fall-back pattern to catch, and "try direct, fall back on failure" is not an
 *   option here the way it is for the mapping update. Publishing this event unconditionally, every
 *   time, and doing the read only in its own Automated Process subscriber context, is the only way
 *   the read is reliable regardless of who captured the payment.
 *
 * WHY THIS DOES NOT GO THROUGH PayForceNotificationService.notify()
 *   notify() always inserts a Notification__c audit row first and only emails once that succeeds.
 *   Even running as Automated Process, that is an unrelated object this feature does not need - a
 *   payer receipt losing its own audit log line is a fair trade against carrying a second object's
 *   worth of CRUD/FLS surface for no reason. Messaging.sendEmail needs no object permission of its
 *   own, so this sends directly.
 *
 * IDEMPOTENCE
 *   Sending the same receipt twice is a nuisance, not a correctness problem the way a duplicated
 *   payment write would be, so there is no ledger here the way PayForceWebhookEventHandler keeps one
 *   for Stripe deliveries. The batch is still deduplicated by Payment__c id before the query, so two
 *   events for the same payment id landing in one trigger invocation only send one email.
 *
 * WHY THE ACTUAL SEND HAPPENS IN A QUEUEABLE, NOT INLINE IN handle()
 *   The PDF attachment is rendered from PayForceReceiptPdf.page via PageReference.getContentAsPDF(),
 *   which Salesforce refuses outright inside any trigger - confirmed directly against this org:
 *   "System.VisualforceException: Getting content from within triggers is currently not supported.",
 *   thrown even though this handler's own subscriber context is otherwise exactly what a Guest-safe
 *   read needs. handle() itself only dedupes the batch and enqueues PdfReceiptSender; everything that
 *   actually touches Payment__c or Visualforce - the query, the plain-text body, the PDF, the send -
 *   happens in that Queueable's own execute(), which is not a trigger and so is not subject to the
 *   restriction, while still running as the same Automated Process user that enqueued it. Queueable
 *   rather than @future for the one further reason that @future methods cannot take an SObject or
 *   collection argument more complex than primitives, and this needs a Set<Id>.
 */
public without sharing class PayForceReceiptEmailHandler {

    /**
     * Bulk-safe: whatever number of events arrive in one trigger invocation, this dedupes to the
     * distinct set of Payment__c ids they name and hands them to one Queueable - see this class's own
     * header on why the actual read and send cannot happen here.
     */
    public static void handle(List<PayForce_Receipt_Email__e> events) {
        if (events == null || events.isEmpty()) {
            return;
        }
        Set<Id> paymentIds = new Set<Id>();
        for (PayForce_Receipt_Email__e event : events) {
            Id paymentId = safeId(event.Payment_Id__c);
            if (paymentId != null) {
                paymentIds.add(paymentId);
            }
        }
        if (paymentIds.isEmpty()) {
            return;
        }

        try {
            System.enqueueJob(new PdfReceiptSender(paymentIds));
        } catch (Exception e) {
            System.debug(LoggingLevel.ERROR,
                'PayForceReceiptEmailHandler could not enqueue receipts for ' + paymentIds + ' - ' +
                    e.getTypeName() + ': ' + e.getMessage());
        }
    }

    /** Database.AllowsCallouts is load bearing, not decorative: Visualforce PDF rendering is
     *  implemented as a callout under the hood - confirmed directly against this org, which throws
     *  "Callout not allowed from this future method" (the same restriction, whichever async flavour)
     *  without it. */
    public class PdfReceiptSender implements Queueable, Database.AllowsCallouts {
        private Set<Id> paymentIds;

        public PdfReceiptSender(Set<Id> paymentIds) {
            this.paymentIds = paymentIds;
        }

        public void execute(QueueableContext context) {
            try {
                sendReceipts(paymentIds);
            } catch (Exception e) {
                System.debug(LoggingLevel.ERROR,
                    'PayForceReceiptEmailHandler could not process ' + paymentIds + ' - ' +
                        e.getTypeName() + ': ' + e.getMessage());
            }
        }
    }

    /**
     * Bulk-safe: whatever number of payment ids the batch names, this issues exactly one query for
     * all of them, then one Messaging.sendEmail per payment with a resolvable address. TestVisible so
     * PayForceReceiptEmailHandlerTest can call it directly rather than through the Queueable - the
     * same reason PayForceRecurringWebhookEventHandlerTest calls that handler's own handle() directly
     * rather than relying on Test.stopTest() to deliver anything async: a Queueable delivered that way
     * keeps its own separate governor-limit scope, so Limits.getEmailInvocations() read back in the
     * enclosing test method cannot see what happened inside it.
     */
    @TestVisible
    private static void sendReceipts(Set<Id> paymentIds) {
        for (Payment__c p : [
            SELECT Id, Name, Amount__c, Currency__c, Status__c, Payment_Method_Type__c,
                   Gateway_Transaction_Token__c, Processed_Date__c, Merchant__r.Name,
                   Recurring_Payment__r.Recipient_Email__c,
                   Payment_Link__r.Payment_Request__r.Recipient_Email__c
            FROM Payment__c
            WHERE Id IN :paymentIds
        ]) {
            List<String> recipients = recipientsFor(p);
            if (recipients.isEmpty()) {
                // A cash-console payment carries neither relationship - nowhere to send one, and not
                // an error: PayForceCashPaymentService never collects a payer's email at all.
                continue;
            }
            sendReceiptEmail(recipients, p);
        }
    }

    /**
     * The payer's own address(es). A recurring payment's Recipient_Email__c comes straight off
     * Recurring_Payment__c; every other payment reaches it only through Payment_Link__c, since
     * Payment__c itself carries no email field at all - see PayForceRecurringWebhookEventHandler's
     * own header on why a renewal's Payment_Link__c is stamped in the first place. Recipient_Email__c
     * is semicolon-joined when a payment request was sent to more than one address (the same field
     * PayForceMyPaymentsController.myPaymentIds and PayForceLinkService.deliver both already split
     * the same way), so every usable address in it gets the receipt, not just the first - though a
     * real record can in practice only ever hold one, since Recipient_Email__c is a genuine Email
     * field on both objects and the platform refuses a semicolon-joined value on any real DML.
     */
    @TestVisible
    private static List<String> recipientsFor(Payment__c p) {
        String raw = (p.Recurring_Payment__r != null) ? p.Recurring_Payment__r.Recipient_Email__c : null;
        if (String.isBlank(raw) && p.Payment_Link__r != null && p.Payment_Link__r.Payment_Request__r != null) {
            raw = p.Payment_Link__r.Payment_Request__r.Recipient_Email__c;
        }
        List<String> addresses = new List<String>();
        if (String.isBlank(raw)) {
            return addresses;
        }
        for (String candidate : raw.split(';')) {
            String trimmed = candidate.trim();
            if (String.isNotBlank(trimmed) && trimmed.contains('@')) {
                addresses.add(trimmed);
            }
        }
        return addresses;
    }

    /**
     * PDF ATTACHMENT TEMPORARILY DISABLED
     *   receiptPdfAttachment (still defined below, just not called) renders PayForceReceiptPdf.page
     *   via getContentAsPDF(). Confirmed directly against this org: the Automated Process user this
     *   Queueable runs as gets "UNKNOWN_EXCEPTION: You do not have sufficient privileges to access
     *   the controller: PayForceReceiptPdfControllerGuest" - and unlike every other failure in this class,
     *   that one is not a normal catchable Apex exception. It fails the whole Queueable job outright
     *   (AsyncApexJob.Status = Failed), which means the plain-text send below never runs either - a
     *   payer gets no receipt at all, not a plain one. Automated Process needs an explicit Apex class
     *   access grant (a permission set assignment) before this can be turned back on; that is a
     *   security change on a system user, not a code change, so it needs sign-off rather than being
     *   made unilaterally. Never throws - a receipt that fails to send is not worth losing the
     *   payment transaction over.
     */
    private static void sendReceiptEmail(List<String> toAddresses, Payment__c p) {
        try {
            Messaging.SingleEmailMessage mail = new Messaging.SingleEmailMessage();
            mail.setToAddresses(toAddresses);
            mail.setSubject('Payment receipt - ' + p.Name);
            mail.setPlainTextBody(receiptBody(p));
            mail.setSaveAsActivity(false);

            Messaging.sendEmail(new List<Messaging.SingleEmailMessage>{ mail }, false);
        } catch (Exception e) {
            System.debug(
                LoggingLevel.WARN,
                'PayForceReceiptEmailHandler could not email a receipt for payment ' + p.Id + ' - ' +
                e.getTypeName() + ': ' + e.getMessage()
            );
        }
    }

    /**
     * The receipt as a PDF, rendered from PayForceReceiptPdf.page - or null, never thrown, whenever
     * it cannot be built. Visualforce rendering is disallowed outright inside a test context, and
     * this handler's own reason for existing is that it runs asynchronously (see this class's own
     * header), so a render failure here must never cost the payer the plain-text receipt that already
     * carries every fact the PDF repeats - the email still goes out, just without the attachment.
     */
    private static Messaging.EmailFileAttachment receiptPdfAttachment(Payment__c p) {
        if (Test.isRunningTest()) {
            return null;
        }
        try {
            PageReference pdfPage = Page.PayForceReceiptPdf;
            pdfPage.getParameters().put('merchant', p.Merchant__r == null ? null : p.Merchant__r.Name);
            pdfPage.getParameters().put('ref', p.Name);
            pdfPage.getParameters().put('amount', formatAmount(p.Amount__c, p.Currency__c));
            pdfPage.getParameters().put('date', p.Processed_Date__c == null ? null : p.Processed_Date__c.format());
            pdfPage.getParameters().put('method', p.Payment_Method_Type__c);
            pdfPage.getParameters().put('txn', p.Gateway_Transaction_Token__c);
            pdfPage.getParameters().put('status', p.Status__c);

            Messaging.EmailFileAttachment attachment = new Messaging.EmailFileAttachment();
            attachment.setFileName('Receipt-' + p.Name + '.pdf');
            attachment.setContentType('application/pdf');
            attachment.setBody(pdfPage.getContentAsPDF());
            return attachment;
        } catch (Exception e) {
            System.debug(
                LoggingLevel.WARN,
                'PayForceReceiptEmailHandler could not render the receipt PDF for payment ' + p.Id + ' - ' +
                e.getTypeName() + ': ' + e.getMessage()
            );
            return null;
        }
    }

    private static String receiptBody(Payment__c p) {
        String merchantName = (p.Merchant__r == null || String.isBlank(p.Merchant__r.Name))
            ? 'the merchant' : p.Merchant__r.Name;
        return
            'Thank you for your payment to ' + merchantName + '.\n\n' +
            'Reference: ' + p.Name + '\n' +
            'Amount: ' + formatAmount(p.Amount__c, p.Currency__c) + '\n' +
            'Date: ' + (p.Processed_Date__c == null ? 'Not yet processed' : p.Processed_Date__c.format()) + '\n' +
            'Payment Method: ' + (String.isBlank(p.Payment_Method_Type__c) ? 'Not specified' : p.Payment_Method_Type__c) + '\n' +
            'Transaction ID: ' + (String.isBlank(p.Gateway_Transaction_Token__c) ? 'Not available' : p.Gateway_Transaction_Token__c) + '\n' +
            'Status: ' + p.Status__c + '\n\n' +
            'This is an automated receipt from GatewayForce.';
    }

    private static String formatAmount(Decimal amount, String currencyCode) {
        if (amount == null) {
            return 'an unknown amount';
        }
        String code = String.isBlank(currencyCode) ? 'USD' : currencyCode;
        return code + ' ' + amount.setScale(2, System.RoundingMode.HALF_UP).format();
    }

    private static Id safeId(String value) {
        if (String.isBlank(value)) {
            return null;
        }
        try {
            return Id.valueOf(value);
        } catch (Exception e) {
            return null;
        }
    }
}
