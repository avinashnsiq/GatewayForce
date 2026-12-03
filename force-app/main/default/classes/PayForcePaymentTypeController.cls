/**
 * PayForcePaymentTypeController
 * ------------------------------
 * Reads and toggles which ways a merchant can be asked to pay - Generate Link, Cash, Schedule
 * Payment, Recurring Payment, EMI - for the Payment Type step in the Configuration Hub.
 *
 * Mirrors PayForceConfigController's Payment Methods pattern (see getPaymentMethods /
 * setMethodEnabled there): the list a person sees is always this fixed catalogue, not whatever
 * Payment_Type__c rows happen to exist, so the five entries are never missing or duplicated
 * regardless of what earlier saves left behind. A catalogue entry nobody has touched yet is
 * represented in memory only - toggling it for the first time is what creates its row.
 *
 * A standalone class rather than an addition to PayForceConfigController, so the existing
 * Configuration Hub steps and their Apex are not touched to add this one.
 */
public with sharing class PayForcePaymentTypeController {

    public class PaymentTypeRow {
        @AuraEnabled public Id id;
        @AuraEnabled public String requestType;
        @AuraEnabled public String label;
        @AuraEnabled public String description;
        @AuraEnabled public Boolean isEnabled;

        /*
         * A catalogue entry the merchant has never touched, so there is no row behind it yet.
         * Defaults to on for every type - see DEFAULT_ON_TYPES. All five work with no config
         * anywhere, so a merchant who has never opened this step must keep seeing exactly those
         * buttons rather than lose them the moment this step exists. EMI was the one exception
         * while it had no feature behind it; it has one now, and joins the rest.
         */
        private PaymentTypeRow(String type) {
            this.requestType = type;
            this.label = type;
            this.isEnabled = DEFAULT_ON_TYPES.contains(type);
        }

        private PaymentTypeRow(Payment_Type__c row) {
            this.id = row.Id;
            this.requestType = row.Request_Type__c;
            this.label = row.Request_Type__c;
            this.isEnabled = row.Is_Enabled__c;
        }
    }

    /** Order matters - it is the order the buttons appear on the Request a Payment card. */
    @TestVisible
    private static final List<String> CATALOGUE = new List<String>{
        'Generate Link', 'Cash', 'Schedule Payment', 'Recurring Payment', 'EMI'
    };

    /** The types with a real feature behind them today - see PaymentTypeRow(String). */
    private static final Set<String> DEFAULT_ON_TYPES = new Set<String>{
        'Generate Link', 'Cash', 'Schedule Payment', 'Recurring Payment', 'EMI'
    };

    private static final Map<String, String> BLURB = new Map<String, String>{
        'Generate Link' => 'Send a payer a one-time link to pay online.',
        'Cash' => 'Record a payment already collected in person.',
        'Schedule Payment' => 'Send the payment link automatically at a future date.',
        'Recurring Payment' => 'Bill a payer automatically on a repeating schedule.',
        'EMI' => 'Quote a payment as monthly instalments, with or without interest.'
    };

    /**
     * The five request types, each carrying whether it is switched on for this merchant.
     *
     * Built from CATALOGUE rather than from the stored rows, the same reasoning
     * PayForceConfigController.getPaymentMethods uses: the list cannot show a type twice however
     * many rows accumulated, and a merchant who has configured nothing yet still sees all five -
     * the four working ones on, EMI off - rather than an empty step or, worse, every button gone.
     */
    @AuraEnabled(cacheable=true)
    public static List<PaymentTypeRow> getPaymentTypes(Id merchantId) {
        Map<String, Payment_Type__c> stored = new Map<String, Payment_Type__c>();
        if (merchantId != null) {
            for (Payment_Type__c row : [
                SELECT Id, Name, Merchant__c, Request_Type__c, Is_Enabled__c
                FROM Payment_Type__c
                WHERE Merchant__c = :merchantId
                WITH USER_MODE
                ORDER BY Is_Enabled__c DESC, CreatedDate
                LIMIT 500
            ]) {
                if (!stored.containsKey(row.Request_Type__c)) {
                    stored.put(row.Request_Type__c, row);
                }
            }
        }

        List<PaymentTypeRow> rows = new List<PaymentTypeRow>();
        for (String type : CATALOGUE) {
            Payment_Type__c stored1 = stored.get(type);
            PaymentTypeRow r = (stored1 == null) ? new PaymentTypeRow(type) : new PaymentTypeRow(stored1);
            r.description = BLURB.get(type);
            rows.add(r);
        }
        return rows;
    }

    /**
     * Which of the five types are switched on for the merchant payforceGenerateLink is raising a
     * request against - what its Generate Link / Cash / Schedule / Recurring buttons each read to
     * decide whether to show themselves. Reuses getPaymentTypes rather than its own query, so the
     * Configuration Hub's list and the record page's buttons can never disagree about a type's
     * state.
     */
    @AuraEnabled(cacheable=true)
    public static Map<String, Boolean> getEnabledPaymentTypes() {
        Merchant__c merchant = PayForceLinkService.defaultMerchant();
        Map<String, Boolean> enabled = new Map<String, Boolean>();
        for (PaymentTypeRow row : getPaymentTypes(merchant == null ? null : merchant.Id)) {
            enabled.put(row.requestType, row.isEnabled);
        }
        return enabled;
    }

    /**
     * Switches one payment type on or off for a merchant.
     *
     * Keyed on the request type rather than a record id, since the list is generated from the
     * fixed catalogue above: a type the merchant has never touched has no row to point at yet,
     * and toggling it for the first time is what creates one.
     */
    @AuraEnabled
    public static Id setPaymentTypeEnabled(Id merchantId, String requestType, Boolean enabled) {
        if (merchantId == null || String.isBlank(requestType)) {
            throw userError('Choose a merchant and a payment type.');
        }
        try {
            List<Payment_Type__c> existing = [
                SELECT Id
                FROM Payment_Type__c
                WHERE Merchant__c = :merchantId AND Request_Type__c = :requestType
                WITH USER_MODE
                ORDER BY CreatedDate
                LIMIT 1
            ];
            Payment_Type__c row = existing.isEmpty()
                ? new Payment_Type__c(
                    Merchant__c = merchantId, Request_Type__c = requestType, Is_Enabled__c = (enabled == true)
                )
                : new Payment_Type__c(Id = existing[0].Id, Is_Enabled__c = (enabled == true));
            upsert row;
            PayForceAuditLogger.log(
                'Update', row.Id, 'Payment_Type__c',
                requestType + (enabled == true ? ' enabled.' : ' disabled.')
            );
            return row.Id;
        } catch (AuraHandledException e) {
            throw e;
        } catch (Exception e) {
            throw userError(e.getMessage());
        }
    }

    /** AuraHandledException.getMessage() returns a generic placeholder unless setMessage() is
     *  also called - see PayForceConfigController.asUserError for the same established pattern. */
    private static AuraHandledException userError(String message) {
        AuraHandledException ex = new AuraHandledException(message);
        ex.setMessage(message);
        return ex;
    }
}