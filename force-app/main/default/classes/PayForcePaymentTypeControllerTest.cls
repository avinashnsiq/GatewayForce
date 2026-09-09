/**
 * Cover for the Payment Type step's catalogue-merge logic - the same shape of test
 * PayForceConfigControllerTest already runs against Payment Methods, since this class was built
 * to the same pattern deliberately.
 */
@IsTest
private class PayForcePaymentTypeControllerTest {

    private static List<String> typesOf(List<PayForcePaymentTypeController.PaymentTypeRow> rows) {
        List<String> out = new List<String>();
        for (PayForcePaymentTypeController.PaymentTypeRow r : rows) {
            out.add(r.requestType);
        }
        return out;
    }

    private static Boolean stateOf(List<PayForcePaymentTypeController.PaymentTypeRow> rows, String type) {
        for (PayForcePaymentTypeController.PaymentTypeRow r : rows) {
            if (r.requestType == type) {
                return r.isEnabled;
            }
        }
        return null;
    }

    @IsTest
    static void catalogueListsAllFiveTypesInOrderEvenWithNothingConfigured() {
        Merchant__c m = PayForceTestDataFactory.merchant();

        Test.startTest();
        List<PayForcePaymentTypeController.PaymentTypeRow> rows = PayForcePaymentTypeController.getPaymentTypes(m.Id);
        Test.stopTest();

        Assert.areEqual(
            new List<String>{ 'Generate Link', 'Cash', 'Schedule Payment', 'Recurring Payment', 'EMI' },
            typesOf(rows),
            'All five catalogue entries show up, in order, even before any is ever toggled.'
        );
        for (PayForcePaymentTypeController.PaymentTypeRow r : rows) {
            Assert.isFalse(r.isEnabled, r.requestType + ' must start off until explicitly enabled.');
            Assert.isNull(r.id, r.requestType + ' has no row yet, so no id to write back to.');
        }
    }

    @IsTest
    static void togglingCreatesOneRowThenReusesIt() {
        Merchant__c m = PayForceTestDataFactory.merchant();

        Test.startTest();
        PayForcePaymentTypeController.setPaymentTypeEnabled(m.Id, 'Cash', true);
        PayForcePaymentTypeController.setPaymentTypeEnabled(m.Id, 'Cash', false);
        PayForcePaymentTypeController.setPaymentTypeEnabled(m.Id, 'Cash', true);
        Test.stopTest();

        List<Payment_Type__c> rows = [
            SELECT Is_Enabled__c FROM Payment_Type__c
            WHERE Merchant__c = :m.Id AND Request_Type__c = 'Cash'
        ];
        Assert.areEqual(1, rows.size(), 'Three toggles must leave one row, not three.');
        Assert.isTrue(rows[0].Is_Enabled__c, 'The last toggle is the one that counts.');
    }

    /** The same bug class PayForceConfigController.getPaymentMethods was built to avoid. */
    @IsTest
    static void duplicateRowsCollapseToOneEntryAndAnEnabledOneWins() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        insert new Payment_Type__c(Merchant__c = m.Id, Request_Type__c = 'Recurring Payment', Is_Enabled__c = false);
        insert new Payment_Type__c(Merchant__c = m.Id, Request_Type__c = 'Recurring Payment', Is_Enabled__c = true);

        Test.startTest();
        List<PayForcePaymentTypeController.PaymentTypeRow> rows = PayForcePaymentTypeController.getPaymentTypes(m.Id);
        Test.stopTest();

        Integer seen = 0;
        for (String t : typesOf(rows)) {
            if (t == 'Recurring Payment') {
                seen++;
            }
        }
        Assert.areEqual(1, seen, 'Two stored rows of one type are still one row on screen.');
        Assert.areEqual(true, stateOf(rows, 'Recurring Payment'),
            'An enabled duplicate wins, so switching a type on is not undone by an older row.');
    }

    @IsTest
    static void togglingRefusesAnIncompleteRequest() {
        Merchant__c m = PayForceTestDataFactory.merchant();

        Test.startTest();
        String refused;
        try {
            PayForcePaymentTypeController.setPaymentTypeEnabled(m.Id, '   ', true);
        } catch (AuraHandledException e) {
            refused = e.getMessage();
        }
        Test.stopTest();

        Assert.areEqual('Choose a merchant and a payment type.', refused,
            'A blank request type is refused, with the real message reaching the caller.');
    }

    @IsTest
    static void togglingRefusesAMissingMerchant() {
        Test.startTest();
        String refused;
        try {
            PayForcePaymentTypeController.setPaymentTypeEnabled(null, 'Cash', true);
        } catch (AuraHandledException e) {
            refused = e.getMessage();
        }
        Test.stopTest();

        Assert.areEqual('Choose a merchant and a payment type.', refused);
    }

    /** With no merchant to filter by, the catalogue still returns - every type off. */
    @IsTest
    static void aNullMerchantStillReturnsTheWholeCatalogueOff() {
        Test.startTest();
        List<PayForcePaymentTypeController.PaymentTypeRow> rows = PayForcePaymentTypeController.getPaymentTypes(null);
        Test.stopTest();

        Assert.areEqual(5, rows.size());
        for (PayForcePaymentTypeController.PaymentTypeRow r : rows) {
            Assert.isFalse(r.isEnabled);
        }
    }
}
