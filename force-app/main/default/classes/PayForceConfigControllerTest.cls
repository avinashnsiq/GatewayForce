/**
 * Cover for the parts of the config controller the hub reads and writes every time it loads.
 *
 * The payment method list is generated from a per-gateway catalogue rather than from stored rows,
 * and that generation has two ways to go quietly wrong: it can show a method the gateway would
 * refuse, and it can lose the on/off state of a row saved under a name the catalogue has since
 * renamed. Both are silent - the page looks fine and says the wrong thing.
 */
@IsTest
private class PayForceConfigControllerTest {
    private static Merchant__c merchantOn(String gatewayName) {
        Merchant__c m = PayForceTestDataFactory.merchant();
        PayForceTestDataFactory.gateway(m, true, gatewayName);
        return m;
    }

    private static List<String> typesOf(List<PayForceConfigController.MethodRow> rows) {
        List<String> out = new List<String>();
        for (PayForceConfigController.MethodRow r : rows) {
            out.add(r.methodType);
        }
        return out;
    }

    private static Boolean stateOf(List<PayForceConfigController.MethodRow> rows, String type) {
        for (PayForceConfigController.MethodRow r : rows) {
            if (r.methodType == type) {
                return r.isEnabled;
            }
        }
        return null;
    }

    @IsTest
    static void listsWhatTheConnectedGatewayTakes() {
        Merchant__c m = merchantOn('Stripe');

        Test.startTest();
        List<PayForceConfigController.MethodRow> rows = PayForceConfigController.getPaymentMethods(m.Id);
        Test.stopTest();

        Assert.areEqual(
            new List<String>{ 'Cards', 'ACH', 'Apple Pay', 'Google Pay' },
            typesOf(rows),
            'Stripe offers exactly its four methods, in catalogue order.'
        );
    }

    /**
     * The whole catalogue, spelled out.
     *
     * This is the specification rather than a sample: each processor takes a different set, and
     * the failure mode is silent - a method listed here that the gateway refuses becomes a button
     * that fails in front of a paying customer, and there is nothing on the admin screen to say so.
     */
    @IsTest
    static void everyGatewayOffersItsOwnMethods() {
        Map<String, List<String>> expected = new Map<String, List<String>>{
            'Stripe' => new List<String>{ 'Cards', 'ACH', 'Apple Pay', 'Google Pay' },
            'Authorize.Net' => new List<String>{ 'Cards', 'ACH', 'Apple Pay', 'PayPal' },
            'PayPal' => new List<String>{ 'PayPal Wallet', 'Pay in 4', 'Cards' },
            'Braintree' => new List<String>{ 'Cards', 'PayPal', 'Venmo', 'Apple Pay', 'Google Pay' },
            'Adyen' => new List<String>{
                'Cards', 'Wallets', 'Regional Direct Debits', 'Local Bank Transfers'
            },
            'Square' => new List<String>{ 'Cards', 'Apple Pay', 'Google Pay', 'Square Pay', 'Gift Cards' },
            'Razorpay' => new List<String>{ 'Cards', 'UPI', 'Net Banking', 'Wallets', 'Pay Later' }
        };

        Test.startTest();
        for (String gateway : expected.keySet()) {
            Assert.areEqual(
                expected.get(gateway),
                PayForceConfigController.methodsFor(gateway),
                gateway + ' offers exactly its own methods, in order.'
            );
        }
        Test.stopTest();

        Assert.isFalse(
            PayForceConfigController.methodsFor('Razorpay').contains('ACH'),
            'ACH is a US rail; Razorpay must never be offered it.'
        );
        Assert.isFalse(
            PayForceConfigController.methodsFor('Stripe').contains('PayPal'),
            'Stripe does not settle PayPal, so it must not be offered.'
        );
    }

    /** A method the gateway cannot take must not appear, however the row got there. */
    @IsTest
    static void aMethodTheGatewayRefusesIsNotOffered() {
        Merchant__c m = merchantOn('Stripe');
        PayForceTestDataFactory.paymentMethod(m, 'PayPal', true);

        Test.startTest();
        List<String> types = typesOf(PayForceConfigController.getPaymentMethods(m.Id));
        Test.stopTest();

        Assert.isFalse(types.contains('PayPal'), 'Stripe does not take PayPal, so it is not listed.');
    }

    /** The bug the list shape was changed to fix: the same method appearing twice. */
    @IsTest
    static void duplicateRowsCollapseToOneEntry() {
        Merchant__c m = merchantOn('Stripe');
        PayForceTestDataFactory.paymentMethod(m, 'Cards', false);
        PayForceTestDataFactory.paymentMethod(m, 'Cards', true);

        Test.startTest();
        List<String> types = typesOf(PayForceConfigController.getPaymentMethods(m.Id));
        Test.stopTest();

        Integer seen = 0;
        for (String t : types) {
            if (t == 'Cards') {
                seen++;
            }
        }
        Assert.areEqual(1, seen, 'Two stored rows of one type are still one row on screen.');
        Assert.areEqual(true, stateOf(PayForceConfigController.getPaymentMethods(m.Id), 'Cards'),
            'An enabled duplicate wins, so switching a method on is not undone by an older row.');
    }

    /** Cards replaced Credit Card and Debit Card; a merchant who had those keeps their setting. */
    @IsTest
    static void anOldNameStillCarriesItsState() {
        Merchant__c m = merchantOn('Stripe');
        PayForceTestDataFactory.paymentMethod(m, 'Credit Card', true);

        Test.startTest();
        List<PayForceConfigController.MethodRow> rows = PayForceConfigController.getPaymentMethods(m.Id);
        Test.stopTest();

        Assert.areEqual(true, stateOf(rows, 'Cards'),
            'A Credit Card row that was on should show Cards as on, not a blank new entry.');
    }

    @IsTest
    static void togglingCreatesOneRowThenReusesIt() {
        Merchant__c m = merchantOn('Stripe');

        Test.startTest();
        PayForceConfigController.setMethodEnabled(m.Id, 'ACH', true);
        PayForceConfigController.setMethodEnabled(m.Id, 'ACH', false);
        PayForceConfigController.setMethodEnabled(m.Id, 'ACH', true);
        Test.stopTest();

        List<Payment_Method__c> rows = [
            SELECT Is_Enabled__c FROM Payment_Method__c
            WHERE Merchant__c = :m.Id AND Method_Type__c = 'ACH'
        ];
        Assert.areEqual(1, rows.size(), 'Three toggles must leave one row, not three.');
        Assert.isTrue(rows[0].Is_Enabled__c, 'The last toggle is the one that counts.');
    }

    @IsTest
    static void togglingRefusesAnIncompleteRequest() {
        Merchant__c m = merchantOn('Stripe');

        Test.startTest();
        String refused;
        try {
            PayForceConfigController.setMethodEnabled(m.Id, '   ', true);
        } catch (AuraHandledException e) {
            refused = 'refused';
        }
        Test.stopTest();

        Assert.areEqual('refused', refused, 'A blank method type is refused rather than stored.');
    }

    /** With nothing connected there is no catalogue to read, so the fallback has to hold. */
    @IsTest
    static void noGatewayStillReturnsSomethingSane() {
        Merchant__c m = PayForceTestDataFactory.merchant();

        Test.startTest();
        List<String> types = typesOf(PayForceConfigController.getPaymentMethods(m.Id));
        Test.stopTest();

        Assert.areEqual(new List<String>{ 'Cards' }, types,
            'Every processor here takes cards, so that is the fallback.');
    }

    // ---------------------------------------------------------------- site and merchant

    /**
     * The site rows reach the browser as a wrapper on purpose: this org is namespaced, and a raw
     * SObject arrives with every custom field prefixed, so a client reading Site_Name__c gets
     * undefined instead of an error.
     */
    @IsTest
    static void siteRowsCarryFlatNames() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        PayForceTestDataFactory.siteConfig(m);

        Test.startTest();
        List<PayForceConfigController.SiteRow> rows = PayForceConfigController.getSiteConfigurations(m.Id);
        Test.stopTest();

        Assert.isFalse(rows.isEmpty(), 'The merchant has a site configuration.');
        Assert.areEqual('GatewayForce Checkout', rows[0].siteName, 'siteName is populated.');
        Assert.isNotNull(rows[0].id, 'The id is what a save writes back to.');
    }

    /** A named row must sort above a half-filled one, because the client binds to the first. */
    @IsTest
    static void anamedSiteSortsAboveAblankOne() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        insert new Site_Configuration__c(Name = 'Portal Configuration', Merchant__c = m.Id, Is_Active__c = true);
        PayForceTestDataFactory.siteConfig(m);

        Test.startTest();
        List<PayForceConfigController.SiteRow> rows = PayForceConfigController.getSiteConfigurations(m.Id);
        Test.stopTest();

        Assert.isNotNull(rows[0].siteName, 'The row the form binds to is the one that has a name.');
    }

    @IsTest
    static void savesTheBusinessProfile() {
        Merchant__c m = PayForceTestDataFactory.merchant();

        Test.startTest();
        PayForceConfigController.saveMerchantProfile(m.Id, 'Borealis Books', 'GBP');
        Test.stopTest();

        Merchant__c saved = [SELECT Name, Default_Currency__c FROM Merchant__c WHERE Id = :m.Id];
        Assert.areEqual('Borealis Books', saved.Name, 'The business name is editable.');
        Assert.areEqual('GBP', saved.Default_Currency__c, 'The currency is editable.');
    }

    @IsTest
    static void refusesAnamelessBusinessProfile() {
        Merchant__c m = PayForceTestDataFactory.merchant();

        Test.startTest();
        String refused;
        try {
            PayForceConfigController.saveMerchantProfile(m.Id, '  ', 'USD');
        } catch (AuraHandledException e) {
            refused = 'refused';
        }
        Test.stopTest();

        Assert.areEqual('refused', refused, 'A blank business name is refused.');
    }

    @IsTest
    static void offersTheCurrenciesTheFieldAllows() {
        Test.startTest();
        List<String> codes = PayForceConfigController.getCurrencyOptions();
        Test.stopTest();

        Assert.isTrue(codes.contains('USD'), 'The dropdown is built from the picklist.');
        Assert.isTrue(codes.contains('INR'), 'Every active value is offered.');
    }
}