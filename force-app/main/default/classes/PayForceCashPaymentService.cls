/**
 * PayForceCashPaymentService
 * --------------------------
 * Records money that arrived outside the gateway - notes and coins handed over at a counter, and
 * anything else settled off-platform that still has to appear in the books.
 *
 * WHY THIS IS NOT A CHECKOUT
 *   Every other path to a Payment__c runs through a processor: an authorisation happens, a token
 *   comes back, and the record is written from what the gateway said. Cash has none of that.
 *   Nobody authorised anything, there is no token, and the only evidence the money exists is that
 *   a user pressed a button. That makes this the one place in GatewayForce where a payment reaches
 *   Captured on a person's word alone, which is why it writes an audit row every single time and
 *   why the payment carries no Gateway_Connection__c to imply a processor was involved.
 *
 * NO GATEWAY IS REQUIRED, DELIBERATELY
 *   getLinkContext blocks a merchant with no live connection, because a link with nowhere to send
 *   the money is useless. Cash is the opposite case: it needs no connection at all, so a merchant
 *   that could never take a card can still record what came in over the counter. Copying the link
 *   flow's gateway check into here would block the one payment method that does not need one.
 *
 * WHY CAPTURED AND PAID, NOT A NEW STATUS
 *   'Captured' on the payment and 'Paid' on the request are the values the transaction KPIs, refund
 *   eligibility and settlement matching already switch on. A parallel value meaning the same thing
 *   would be invisible to all three - a cash payment would vanish from the dashboard, could not be
 *   refunded, and would never reconcile - so this reuses the vocabulary rather than forking it.
 *
 * WHY A NEW REQUEST RATHER THAN SETTLING AN OPEN ONE
 *   A cash payment creates its own Payment_Request__c, already marked Paid, instead of hunting for
 *   an outstanding ask to close. Guessing which open request a handful of notes was meant for -
 *   matching on amount, or on age - is the kind of inference that silently settles the wrong one.
 *   Both records carry Related_Record_Id__c, so the pair appears on the record page either way.
 *
 * SHARING
 *   `with sharing`, per UNIVERSAL RULE 8. Every caller is an authenticated internal user recording
 *   a payment against a record they are looking at; there is no guest path into this class.
 */
public with sharing class PayForceCashPaymentService {
    // ================================================================================
    // DEPLOYED PICKLIST VALUES
    // Payment__c.Status__c, Payment__c.Payment_Method_Type__c, Payment__c.Capture_Type__c,
    // Payment__c.Initiation_Channel__c and Payment_Request__c.Status__c are all restricted, so an
    // unrecognised value is rejected by the platform rather than silently stored.
    // ================================================================================

    private static final String PAYMENT_STATUS_CAPTURED = 'Captured';
    private static final String REQUEST_STATUS_PAID = 'Paid';

    /** Added to the restricted Payment_Method_Type__c value set for exactly this flow. */
    private static final String METHOD_TYPE_CASH = 'Cash';

    /** Payment__c.Payment_Type__c / Payment_Request__c.Payment_Type__c - added for the Recurring Payment feature. */
    private static final String PAYMENT_TYPE_CASH = 'Cash';

    /** No link, no portal, no API - a user recorded it against the record in front of them. */
    private static final String INITIATION_CHANNEL_DIRECT = 'Direct Charge';

    /** Cash is in hand the moment it is handed over. There is no second step to capture it. */
    private static final String CAPTURE_TYPE_AUTO = 'Auto';

    private static final String AUDIT_EVENT_PAYMENT_PROCESSED = 'Payment Processed';
    private static final String DEFAULT_CURRENCY = 'USD';

    private static final String NO_MERCHANT_MESSAGE =
        'No merchant is set up yet. Finish the Configuration Hub first.';
    private static final String BAD_AMOUNT_MESSAGE = 'Enter an amount greater than zero.';

    /** Cached active values of Payment__c.Currency__c, so the describe runs once per transaction. */
    private static Set<String> paymentCurrencyValues;

    // ================================================================================
    // WRAPPER
    // ================================================================================

    /** What the card shows after the money is recorded. */
    public class CashPayment {
        @AuraEnabled public Id paymentId;
        @AuraEnabled public Id paymentRequestId;
        @AuraEnabled public String paymentName;
        @AuraEnabled public Decimal amount;
        @AuraEnabled public String currencyCode;
        @AuraEnabled public String paymentStatus;
        @AuraEnabled public String requestStatus;
        @AuraEnabled public String methodType;
        @AuraEnabled public Datetime processedOn;
    }

    // ================================================================================
    // RECORD
    // ================================================================================

    /**
     * Books a cash payment against a record and returns what was written.
     *
     * @param recordId      the record the money was collected against. Null is allowed - the app
     *                      page has no record - and simply produces an unattached pair.
     * @param amount        must be greater than zero. Rounded to two places, like every other
     *                      amount GatewayForce stores.
     * @param currencyCode  validated against the deployed Currency__c value set and ignored if it
     *                      is not one, rather than failing the whole write over a display detail.
     * @param note          free text from the card's message box, stored on the request.
     */
    @AuraEnabled
    public static CashPayment recordCashPayment(Id recordId, Decimal amount, String currencyCode, String note) {
        if (amount == null || amount <= 0) {
            throw new AuraHandledException(BAD_AMOUNT_MESSAGE);
        }

        Merchant__c merchant = PayForceLinkService.defaultMerchant();
        if (merchant == null) {
            throw new AuraHandledException(NO_MERCHANT_MESSAGE);
        }

        Decimal booked = amount.setScale(2, System.RoundingMode.HALF_UP);
        Datetime receivedOn = System.now();
        String relatedRecordId = (recordId == null) ? null : String.valueOf(recordId);

        /*
         * The payment is written first so the request can point at it in the same breath. Doing it
         * the other way round would mean insert, insert, update - three statements to record one
         * handful of notes, and a window where a Paid request points at nothing.
         */
        Payment__c payment = new Payment__c(
            Merchant__c = merchant.Id,
            Amount__c = booked,
            Status__c = PAYMENT_STATUS_CAPTURED,
            Capture_Type__c = CAPTURE_TYPE_AUTO,
            Payment_Method_Type__c = METHOD_TYPE_CASH,
            Initiation_Channel__c = INITIATION_CHANNEL_DIRECT,
            Processed_Date__c = receivedOn,
            Related_Record_Id__c = relatedRecordId,
            Payment_Type__c = PAYMENT_TYPE_CASH
            // Gateway_Connection__c is left null on purpose: no processor touched this money, and
            // naming one would make the payment look like a card transaction to every screen that
            // reads the connection.
        );
        String resolvedCurrency = resolveCurrency(currencyCode);
        if (resolvedCurrency != null) {
            payment.Currency__c = resolvedCurrency;
        }
        insert payment;

        Payment_Request__c request = new Payment_Request__c(
            Merchant__c = merchant.Id,
            Payment__c = payment.Id,
            Amount__c = booked,
            Status__c = REQUEST_STATUS_PAID,
            // Settled the moment it was raised, so the due date is today rather than a week out.
            Due_Date__c = receivedOn.date(),
            Sent_Date__c = receivedOn,
            Message__c = note,
            Related_Record_Id__c = relatedRecordId,
            Payment_Type__c = PAYMENT_TYPE_CASH
        );
        insert request;

        /*
         * Written after the records commit, and never allowed to fail the transaction - the logger
         * swallows its own errors. A cash payment is the only Captured payment in the system with
         * no gateway response behind it, so who recorded it is the only trail there is.
         */
        PayForceAuditLogger.log(
            AUDIT_EVENT_PAYMENT_PROCESSED,
            payment.Id,
            'Payment__c',
            'Cash payment of ' + (resolvedCurrency == null ? '' : resolvedCurrency + ' ') +
                booked.format() + ' recorded against ' +
                (relatedRecordId == null ? 'no record' : relatedRecordId) +
                ' by ' + UserInfo.getUserId() + '. No gateway was involved.'
        );

        return describe(payment, request, resolvedCurrency);
    }

    // ================================================================================
    // HELPERS
    // ================================================================================

    /** Re-read so the card can show the payment number the platform assigned. */
    private static CashPayment describe(Payment__c payment, Payment_Request__c request, String currencyCode) {
        CashPayment out = new CashPayment();
        out.paymentId = payment.Id;
        out.paymentRequestId = request.Id;
        out.amount = payment.Amount__c;
        out.currencyCode = currencyCode;
        out.paymentStatus = payment.Status__c;
        out.requestStatus = request.Status__c;
        out.methodType = payment.Payment_Method_Type__c;
        out.processedOn = payment.Processed_Date__c;

        for (Payment__c saved : [SELECT Name FROM Payment__c WHERE Id = :payment.Id WITH USER_MODE LIMIT 1]) {
            out.paymentName = saved.Name;
        }
        return out;
    }

    /**
     * The currency to store, or null to leave the field unset.
     *
     * Currency__c is restricted, so a code outside the deployed set would reject the whole insert.
     * Losing a display detail is a far smaller failure than losing the record of money received,
     * so an unrecognised code falls back to the default and then to leaving the field alone.
     */
    private static String resolveCurrency(String currencyCode) {
        String candidate = String.isBlank(currencyCode) ? DEFAULT_CURRENCY : currencyCode.trim().toUpperCase();
        if (isSupportedPaymentCurrency(candidate)) {
            return candidate;
        }
        return isSupportedPaymentCurrency(DEFAULT_CURRENCY) ? DEFAULT_CURRENCY : null;
    }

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
}