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
            new List<String>{ 'Credit Card', 'Debit Card', 'ACH', 'Apple Pay', 'UPI' },
            typesOf(rows),
            'Stripe offers exactly its five methods, in catalogue order.'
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
            'Stripe' => new List<String>{ 'Credit Card', 'Debit Card', 'ACH', 'Apple Pay', 'UPI' },
            'Authorize.Net' => new List<String>{ 'Credit Card', 'Debit Card', 'ACH' },
            'PayPal' => new List<String>{ 'PayPal Wallet', 'Pay in 4', 'Credit Card', 'Debit Card' },
            'Braintree' => new List<String>{ 'Credit Card', 'Debit Card', 'ACH' },
            'Adyen' => new List<String>{
                'Credit Card', 'Debit Card', 'Wallets', 'Regional Direct Debits', 'Local Bank Transfers'
            },
            'Square' => new List<String>{ 'Credit Card', 'Debit Card', 'Apple Pay', 'UPI', 'Square Pay', 'Gift Cards' },
            'Razorpay' => new List<String>{ 'Credit Card', 'Debit Card', 'UPI', 'Net Banking', 'Wallets', 'Pay Later' }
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
        PayForceTestDataFactory.paymentMethod(m, 'Credit Card', false);
        PayForceTestDataFactory.paymentMethod(m, 'Credit Card', true);

        Test.startTest();
        List<String> types = typesOf(PayForceConfigController.getPaymentMethods(m.Id));
        Test.stopTest();

        Integer seen = 0;
        for (String t : types) {
            if (t == 'Credit Card') {
                seen++;
            }
        }
        Assert.areEqual(1, seen, 'Two stored rows of one type are still one row on screen.');
        Assert.areEqual(true, stateOf(PayForceConfigController.getPaymentMethods(m.Id), 'Credit Card'),
            'An enabled duplicate wins, so switching a method on is not undone by an older row.');
    }

    /** Credit Card and Debit Card replaced the combined Cards row; a merchant who had it keeps the setting on both. */
    @IsTest
    static void anOldNameStillCarriesItsState() {
        Merchant__c m = merchantOn('Stripe');
        PayForceTestDataFactory.paymentMethod(m, 'Cards', true);

        Test.startTest();
        List<PayForceConfigController.MethodRow> rows = PayForceConfigController.getPaymentMethods(m.Id);
        Test.stopTest();

        Assert.areEqual(true, stateOf(rows, 'Credit Card'),
            'A Cards row that was on should show Credit Card as on, not a blank new entry.');
        Assert.areEqual(true, stateOf(rows, 'Debit Card'),
            'A Cards row that was on should show Debit Card as on too, not a blank new entry.');
    }

    /** Google Pay's row was renamed UPI on the gateways that use it; the old row's state carries over. */
    @IsTest
    static void googlePaysOldRowCarriesIntoUpi() {
        Merchant__c m = merchantOn('Stripe');
        PayForceTestDataFactory.paymentMethod(m, 'Google Pay', true);

        Test.startTest();
        List<PayForceConfigController.MethodRow> rows = PayForceConfigController.getPaymentMethods(m.Id);
        Test.stopTest();

        Assert.areEqual(true, stateOf(rows, 'UPI'),
            'A Google Pay row that was on should show UPI as on, not a blank new entry.');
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

        Assert.areEqual(new List<String>{ 'Credit Card', 'Debit Card' }, types,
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

    // ------------------------------------------------------------------ getWebhookUrl

    @IsTest
    static void webhookUrlIsBuiltFromTheSavedSiteUrl() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Site_Configuration__c sc = PayForceTestDataFactory.siteConfig(m);
        update new Site_Configuration__c(Id = sc.Id, Site_URL__c = 'gatewayforce2-dev-ed.develop.my.site.com');

        Test.startTest();
        String url = PayForceConfigController.getWebhookUrl(m.Id, 'Stripe');
        Test.stopTest();

        Assert.areEqual(
            'https://gatewayforce2-dev-ed.develop.my.site.com/services/apexrest/GatewayForce/gatewayforce/webhook/stripe/' + m.Id,
            url,
            'https:// is added and the merchant id is appended, matching PayForceWebhookResourceGuest.'
        );
    }

    @IsTest
    static void webhookUrlForAuthorizeNetIsTheV2RouteWithNoMerchantId() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Site_Configuration__c sc = PayForceTestDataFactory.siteConfig(m);
        update new Site_Configuration__c(Id = sc.Id, Site_URL__c = 'gatewayforce2-dev-ed.develop.my.site.com');

        Test.startTest();
        String url = PayForceConfigController.getWebhookUrl(m.Id, 'Authorize.Net');
        Test.stopTest();

        Assert.areEqual(
            'https://gatewayforce2-dev-ed.develop.my.site.com/services/apexrest/GatewayForce/gatewayforce/webhook/v2/authorizenet',
            url,
            'Authorize.Net posts to the router, keyed by gateway; the merchant is found from the transaction.'
        );
        Assert.isFalse(url.contains('/stripe'), 'Never the Stripe route: its verifier would answer 401.');
    }

    @IsTest
    static void webhookUrlFollowsTheActiveGatewayWhenNoneIsNamed() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Site_Configuration__c sc = PayForceTestDataFactory.siteConfig(m);
        update new Site_Configuration__c(Id = sc.Id, Site_URL__c = 'example.my.site.com');
        PayForceTestDataFactory.gateway(m, true, 'Authorize.Net');

        Test.startTest();
        String url = PayForceConfigController.getWebhookUrl(m.Id, null);
        Test.stopTest();

        Assert.isTrue(url.endsWith('/webhook/v2/authorizenet'), 'With Authorize.Net connected, its URL is shown.');
    }

    @IsTest
    static void webhookUrlFollowsAnActiveStripeConnectionWhenNoneIsNamed() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Site_Configuration__c sc = PayForceTestDataFactory.siteConfig(m);
        update new Site_Configuration__c(Id = sc.Id, Site_URL__c = 'example.my.site.com');
        PayForceTestDataFactory.gateway(m, true, 'Stripe');

        Test.startTest();
        String url = PayForceConfigController.getWebhookUrl(m.Id, '');
        Test.stopTest();

        Assert.isTrue(url.endsWith('/webhook/stripe/' + m.Id), 'With Stripe connected, Stripe\'s URL is shown, unchanged.');
    }

    @IsTest
    static void webhookUrlIsNullForAGatewayWithNoWebhookEndpoint() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Site_Configuration__c sc = PayForceTestDataFactory.siteConfig(m);
        update new Site_Configuration__c(Id = sc.Id, Site_URL__c = 'example.my.site.com');

        Test.startTest();
        String adyen = PayForceConfigController.getWebhookUrl(m.Id, 'Adyen');
        String square = PayForceConfigController.getWebhookUrl(m.Id, 'Square');
        String noneActive = PayForceConfigController.getWebhookUrl(m.Id, null);
        Test.stopTest();

        Assert.isNull(adyen, 'No Adyen endpoint exists, so no URL is offered.');
        Assert.isNull(square, 'No Square endpoint exists, so no URL is offered.');
        Assert.isNull(noneActive, 'No gateway named and none active: nothing to build.');
    }

    @IsTest
    static void webhookUrlKeepsAnAlreadyQualifiedScheme() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Site_Configuration__c sc = PayForceTestDataFactory.siteConfig(m);
        update new Site_Configuration__c(Id = sc.Id, Site_URL__c = 'https://example.my.site.com/');

        Test.startTest();
        String url = PayForceConfigController.getWebhookUrl(m.Id, 'Stripe');
        Test.stopTest();

        Assert.isTrue(url.startsWith('https://example.my.site.com/services/apexrest'),
            'A trailing slash on the stored URL must not become a double slash.');
        Assert.isFalse(url.contains('https://https://'), 'A URL that already has a scheme keeps exactly one.');
    }

    @IsTest
    static void webhookUrlIsNullWithNoSiteUrlSaved() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        PayForceTestDataFactory.siteConfig(m); // Site_URL__c left blank, as the factory leaves it.

        Test.startTest();
        String url = PayForceConfigController.getWebhookUrl(m.Id, 'Stripe');
        Test.stopTest();

        Assert.isNull(url, 'Nothing to build a link from yet - the page should ask for the URL first.');
    }

    @IsTest
    static void webhookUrlIsNullWithNoMerchant() {
        Test.startTest();
        String url = PayForceConfigController.getWebhookUrl(null, 'Stripe');
        Test.stopTest();

        Assert.isNull(url);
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

    // ------------------------------------------------------------------ the checkout's chip row

    /** What a merchant who moved from PayPal to Authorize.Net still has switched on, in their own order. */
    private static List<String> leftoverRows() {
        return new List<String>{ 'Credit Card', 'Debit Card', 'ACH', 'Apple Pay', 'PayPal Wallet', 'Pay in 4' };
    }

    @IsTest
    static void checkoutChipsOnAuthorizeNetDropPayPalsMethods() {
        List<String> chips = PayForceConfigController.narrowToGateway('Authorize.Net', leftoverRows());

        Assert.areEqual(
            new List<String>{ 'Credit Card', 'Debit Card', 'ACH' }, chips,
            'Authorize.Net takes cards and ACH here; Apple Pay, PayPal Wallet and Pay in 4 are not its methods.'
        );
    }

    @IsTest
    static void checkoutChipsOnPayPalDropEveryOtherGatewaysMethods() {
        List<String> chips = PayForceConfigController.narrowToGateway('PayPal', leftoverRows());

        Assert.areEqual(
            new List<String>{ 'Credit Card', 'Debit Card', 'PayPal Wallet', 'Pay in 4' }, chips,
            'PayPal takes no ACH and no Apple Pay here, and keeps the merchant\'s order.'
        );
    }

    @IsTest
    static void checkoutChipsOnBraintreeAreCardsAndAchOnly() {
        Assert.areEqual(
            new List<String>{ 'Credit Card', 'Debit Card', 'ACH' },
            PayForceConfigController.narrowToGateway('Braintree', leftoverRows())
        );
    }

    @IsTest
    static void checkoutChipsKeepUpiAndAppleWhereStripeTakesThem() {
        List<String> chips = PayForceConfigController.narrowToGateway(
            'Stripe', new List<String>{ 'Credit Card', 'UPI', 'Apple Pay', 'Pay in 4' }
        );

        Assert.areEqual(new List<String>{ 'Credit Card', 'UPI', 'Apple Pay' }, chips);
    }

    @IsTest
    static void checkoutChipsTreatTheOldCombinedCardsRowAsBothCardChips() {
        List<String> chips = PayForceConfigController.narrowToGateway(
            'Authorize.Net', new List<String>{ 'Cards', 'ACH', 'PayPal Wallet' }
        );

        Assert.areEqual(
            new List<String>{ 'Credit Card', 'Debit Card', 'ACH' }, chips,
            'A merchant who still has the original Cards row on keeps both card chips; the PayPal row is dropped.'
        );
    }

    @IsTest
    static void checkoutChipsHandleNothingEnabled() {
        Assert.isTrue(PayForceConfigController.narrowToGateway('PayPal', null).isEmpty());
        Assert.isTrue(PayForceConfigController.narrowToGateway('PayPal', new List<String>()).isEmpty());
    }
}
