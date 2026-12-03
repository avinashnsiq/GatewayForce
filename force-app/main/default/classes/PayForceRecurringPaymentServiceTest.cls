/**
 * Tests for PayForceRecurringPaymentService.
 */
@IsTest
private class PayForceRecurringPaymentServiceTest {

    private static String sessionJson(String sessionId) {
        return '{"id":"' + sessionId + '","object":"checkout.session","url":"https://checkout.stripe.com/pay/' +
            sessionId + '"}';
    }

    /** Delegates to the shared fixture - see PayForceTestDataFactory.payerAccount on why it is shared. */
    private static Account payerAccountFor(String email) {
        return PayForceTestDataFactory.payerAccount(email);
    }

    /**
     * The Payment_Link__c getRecurringCheckoutUrl actually reads - the one startRecurringPayment
     * raises alongside the subscription, carrying the Stripe session id as its token and the Stripe
     * URL in Checkout_Url__c.
     */
    private static Payment_Link__c linkCarrying(Merchant__c m, String token, String checkoutUrl) {
        Payment_Link__c link = PayForceTestDataFactory.link(PayForceTestDataFactory.request(m, 15), token);
        update new Payment_Link__c(Id = link.Id, Checkout_Url__c = checkoutUrl);
        return link;
    }

    private static String subscriptionJson(String subscriptionId) {
        return '{"id":"' + subscriptionId + '","object":"subscription","status":"canceled",' +
            '"customer":"cus_test_123","current_period_end":1735689600}';
    }

    // ------------------------------------------------------------------ validation

    @IsTest
    static void anAmountOfZeroOrLessIsRejected() {
        try {
            PayForceRecurringPaymentService.startRecurringPayment(
                null, 0, 'USD', 'Monthly', 'desc', 'payer@example.com', null
            );
            Assert.fail('Expected an AuraHandledException for a non-positive amount.');
        } catch (AuraHandledException e) {
            Assert.isTrue(true);
        }
    }

    @IsTest
    static void anUnrecognisedFrequencyIsRejected() {
        try {
            PayForceRecurringPaymentService.startRecurringPayment(
                null, 25, 'USD', 'Weekly', 'desc', 'payer@example.com', null
            );
            Assert.fail('Expected an AuraHandledException for an unsupported frequency.');
        } catch (AuraHandledException e) {
            Assert.isTrue(true);
        }
    }

    @IsTest
    static void aMalformedEmailIsRejected() {
        try {
            PayForceRecurringPaymentService.startRecurringPayment(
                null, 25, 'USD', 'Monthly', 'desc', 'not-an-email', null
            );
            Assert.fail('Expected an AuraHandledException for a malformed email.');
        } catch (AuraHandledException e) {
            Assert.isTrue(true);
        }
    }

    @IsTest
    static void noMerchantConfiguredIsReportedPlainly() {
        // No Merchant__c exists in this transaction, so defaultMerchant() returns null.
        try {
            PayForceRecurringPaymentService.startRecurringPayment(
                null, 25, 'USD', 'Monthly', 'desc', 'payer@example.com', null
            );
            Assert.fail('Expected an AuraHandledException when no merchant is configured.');
        } catch (AuraHandledException e) {
            Assert.isTrue(true);
        }
    }

    @IsTest
    static void aMerchantWithNoActiveGatewayIsReportedPlainly() {
        PayForceTestDataFactory.merchant();

        try {
            PayForceRecurringPaymentService.startRecurringPayment(
                null, 25, 'USD', 'Monthly', 'desc', 'payer@example.com', null
            );
            Assert.fail('Expected an AuraHandledException when there is no active gateway.');
        } catch (AuraHandledException e) {
            Assert.isTrue(true);
        }
    }

    @IsTest
    static void aNonStripeGatewayIsRefusedByName() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        PayForceTestDataFactory.gateway(m, true, 'Other');

        try {
            PayForceRecurringPaymentService.startRecurringPayment(
                null, 25, 'USD', 'Monthly', 'desc', 'payer@example.com', null
            );
            Assert.fail('Expected an AuraHandledException for a non-Stripe gateway.');
        } catch (AuraHandledException e) {
            Assert.isTrue(e.getMessage().contains('Stripe'));
        }
    }

    // ------------------------------------------------------------------ happy path

    @IsTest
    static void startRecurringPaymentCreatesTheStandingRecordsAndReturnsTheCheckoutLink() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        PayForceTestDataFactory.gateway(m, true, 'Stripe');
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, sessionJson('cs_test_001')));

        Test.startTest();
        PayForceRecurringPaymentService.RecurringPaymentResult result = PayForceRecurringPaymentService.startRecurringPayment(
            null, 49.99, 'usd', 'Monthly', 'Monthly support plan', 'payer@example.com', null
        );
        Test.stopTest();

        Assert.isNotNull(result.recurringPaymentId);
        Assert.isNotNull(result.paymentRequestId);
        Assert.isNotNull(result.paymentLinkId);
        Assert.areEqual('https://checkout.stripe.com/pay/cs_test_001', result.checkoutUrl);
        Assert.areEqual('Monthly', result.frequency);
        Assert.areEqual('USD', result.currencyCode);
        Assert.areEqual(49.99, result.amount);

        Recurring_Payment__c recurring = [
            SELECT Status__c, Frequency__c, Amount__c, Currency__c, Merchant__c, Payment_Request__c,
                   Stripe_Checkout_Session_Id__c, Recipient_Email__c, Description__c, Checkout_Url__c
            FROM Recurring_Payment__c
            WHERE Id = :result.recurringPaymentId
        ];
        Assert.areEqual('Pending Setup', recurring.Status__c, 'Not yet Active until checkout.session.completed arrives.');
        Assert.areEqual('Monthly', recurring.Frequency__c);
        Assert.areEqual(49.99, recurring.Amount__c);
        Assert.areEqual('USD', recurring.Currency__c);
        Assert.areEqual(m.Id, recurring.Merchant__c);
        Assert.areEqual(result.paymentRequestId, recurring.Payment_Request__c);
        Assert.areEqual('cs_test_001', recurring.Stripe_Checkout_Session_Id__c);
        Assert.areEqual('payer@example.com', recurring.Recipient_Email__c);
        Assert.areEqual('https://checkout.stripe.com/pay/cs_test_001', recurring.Checkout_Url__c,
            'The authoritative copy of the checkout link - Payment_Link__c.Link_Token_URL__c cannot hold it, see startRecurringPayment.');

        Payment_Request__c request = [
            SELECT Status__c, Payment_Type__c, Amount__c, Recipient_Email__c
            FROM Payment_Request__c
            WHERE Id = :result.paymentRequestId
        ];
        Assert.areEqual('Sent', request.Status__c);
        Assert.areEqual('Recurring', request.Payment_Type__c);
        Assert.areEqual(49.99, request.Amount__c);

        Payment_Link__c link = [SELECT Link_Token_URL__c, Status__c FROM Payment_Link__c WHERE Id = :result.paymentLinkId];
        Assert.isNull(link.Link_Token_URL__c, 'Too small a field for Stripe\'s own hosted URL - left unset, see startRecurringPayment.');
        Assert.areEqual('Active', link.Status__c);
    }

    @IsTest
    static void startRecurringPaymentCarriesTheRelatedRecordIdWhenGivenOne() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        PayForceTestDataFactory.gateway(m, true, 'Stripe');
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, sessionJson('cs_test_002')));

        Test.startTest();
        PayForceRecurringPaymentService.RecurringPaymentResult result = PayForceRecurringPaymentService.startRecurringPayment(
            m.Id, 10, 'USD', 'Yearly', 'desc', 'payer@example.com', null
        );
        Test.stopTest();

        Payment_Request__c request = [SELECT Related_Record_Id__c FROM Payment_Request__c WHERE Id = :result.paymentRequestId];
        Assert.areEqual(String.valueOf(m.Id), request.Related_Record_Id__c);
    }

    // ------------------------------------------------------------------ Community audience

    /**
     * The one behaviour this whole feature is for: a Community-targeted link is the
     * GatewayForce-hosted /link page, not Stripe's own hosted URL - audience=community and
     * kind=recurring exactly as payforceLinkLanding/payforceCheckout expect them, built from
     * Site_Configuration__c the same way PayForceLinkService.checkoutUrl builds its own.
     */
    @IsTest
    static void aCommunityRecipientGetsTheGatewayForceHostedLinkNotStripes() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        PayForceTestDataFactory.gateway(m, true, 'Stripe');
        Site_Configuration__c site = PayForceTestDataFactory.siteConfig(m);
        update new Site_Configuration__c(Id = site.Id, Site_URL__c = 'gatewayforce-test.my.site.com');
        payerAccountFor('payer@example.com');
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, sessionJson('cs_test_community')));

        Test.startTest();
        PayForceRecurringPaymentService.RecurringPaymentResult result = PayForceRecurringPaymentService.startRecurringPayment(
            null, 15, 'USD', 'Monthly', 'desc', 'payer@example.com', 'Community'
        );
        Test.stopTest();

        // Raised from no record, so no id is claimed at all - exactly as PayForceLinkService.linkQuery
        // omits it. An empty id= is not the same thing to payforceCheckout's mismatch guard.
        String expected = 'https://gatewayforce-test.my.site.com/link' +
            '?t=cs_test_community&audience=community&kind=recurring';
        Assert.areEqual(expected, result.checkoutUrl,
            'The delivered link, not Stripe\'s own URL, is what a Community payer and the email both get.');

        Payment_Link__c link = [
            SELECT Recipient_User_Type__c, Site_Configuration__c
            FROM Payment_Link__c
            WHERE Id = :result.paymentLinkId
        ];
        Assert.areEqual('Community', link.Recipient_User_Type__c);
        Assert.areEqual(site.Id, link.Site_Configuration__c);

        // Stripe's own URL is still exactly what was created and stored - only the delivered/
        // emailed copy differs for Community, not the subscription actually started.
        Recurring_Payment__c recurring = [SELECT Checkout_Url__c FROM Recurring_Payment__c WHERE Id = :result.recurringPaymentId];
        Assert.areEqual('https://checkout.stripe.com/pay/cs_test_community', recurring.Checkout_Url__c);
    }

    /**
     * The id in the delivered link is the record the payer is paying FOR, never the request's own id.
     *
     * This is the regression that took the whole flow down in the org. payforceCheckout compares the
     * id in the address against the checkout context's relatedRecordId - which is
     * Payment_Request__c.Related_Record_Id__c - and refuses the page outright when they disagree,
     * on the reasoning that a mismatch means the address was edited. Sending the request's own id
     * guaranteed that disagreement for every link raised from a record: the payer signed in as
     * instructed and was met with "This payment link is not valid." for a link the server had
     * already resolved as valid.
     *
     * The app-page case above passes no record and so claims no id, which is why that one worked
     * throughout and hid this.
     */
    @IsTest
    static void theDeliveredLinkClaimsTheRelatedRecordNotThePaymentRequest() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        PayForceTestDataFactory.gateway(m, true, 'Stripe');
        Site_Configuration__c site = PayForceTestDataFactory.siteConfig(m);
        update new Site_Configuration__c(Id = site.Id, Site_URL__c = 'gatewayforce-test.my.site.com');
        Account payer = payerAccountFor('payer@example.com');
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, sessionJson('cs_test_fromrecord')));

        Test.startTest();
        PayForceRecurringPaymentService.RecurringPaymentResult result = PayForceRecurringPaymentService.startRecurringPayment(
            payer.Id, 15, 'USD', 'Monthly', 'desc', 'payer@example.com', 'Community'
        );
        Test.stopTest();

        Assert.isTrue(result.checkoutUrl.contains('id=' + payer.Id),
            'The delivered link claims the record the subscription was raised from: ' + result.checkoutUrl);
        Assert.isFalse(result.checkoutUrl.contains('id=' + result.paymentRequestId),
            'The request\'s own id is not what the checkout compares against, and sending it is what ' +
            'made every record-raised recurring link resolve to "This payment link is not valid."');

        // And it agrees with the field the checkout actually reads back.
        Payment_Request__c request = [
            SELECT Related_Record_Id__c FROM Payment_Request__c WHERE Id = :result.paymentRequestId
        ];
        Assert.areEqual(String.valueOf(payer.Id), request.Related_Record_Id__c,
            'The id in the link and Related_Record_Id__c have to be the same record, or the guard fires.');
    }

    /**
     * The Sharing Set has nothing to match without this, which is the whole reason a Community payer
     * who signed in exactly as instructed was told the payment was not available to their account.
     */
    @IsTest
    static void aCommunityRecipientStampsThePayerAccountOnBothTheRequestAndTheLink() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        PayForceTestDataFactory.gateway(m, true, 'Stripe');
        Site_Configuration__c site = PayForceTestDataFactory.siteConfig(m);
        update new Site_Configuration__c(Id = site.Id, Site_URL__c = 'gatewayforce-test.my.site.com');
        Account payer = payerAccountFor('community.payer@example.com');
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, sessionJson('cs_test_stamped')));

        Test.startTest();
        PayForceRecurringPaymentService.RecurringPaymentResult result = PayForceRecurringPaymentService.startRecurringPayment(
            null, 20, 'USD', 'Monthly', 'desc', 'community.payer@example.com', 'Community'
        );
        Test.stopTest();

        Payment_Request__c request = [SELECT Payer_Account__c FROM Payment_Request__c WHERE Id = :result.paymentRequestId];
        Payment_Link__c link = [SELECT Payer_Account__c FROM Payment_Link__c WHERE Id = :result.paymentLinkId];
        Assert.areEqual(payer.Id, request.Payer_Account__c, 'The Sharing Set is declared per object - the request carries it too.');
        Assert.areEqual(payer.Id, link.Payer_Account__c, 'Without this the payer reaches no Payment_Link__c and the checkout refuses them.');
    }

    /** Guest has no account to reach anything with, and must not be given one. */
    @IsTest
    static void aGuestRecipientNeverStampsAPayerAccountEvenWhenTheAddressIsAContact() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        PayForceTestDataFactory.gateway(m, true, 'Stripe');
        payerAccountFor('known.contact@example.com');
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, sessionJson('cs_test_guest_acct')));

        Test.startTest();
        PayForceRecurringPaymentService.RecurringPaymentResult result = PayForceRecurringPaymentService.startRecurringPayment(
            null, 20, 'USD', 'Monthly', 'desc', 'known.contact@example.com', 'Guest'
        );
        Test.stopTest();

        Payment_Link__c link = [SELECT Payer_Account__c FROM Payment_Link__c WHERE Id = :result.paymentLinkId];
        Assert.isNull(link.Payer_Account__c, 'A Guest link is opened without signing in - there is no account behind it to match.');
    }

    /**
     * Refused before the callout, so nothing is left behind on Stripe either - the same guarantee
     * aFailedCheckoutSessionCreatesNoRecordsAndThrows makes from the other direction.
     */
    @IsTest
    static void aCommunityRecipientWhoIsNobodyInThisOrgIsRefusedBeforeStripeIsCalled() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        PayForceTestDataFactory.gateway(m, true, 'Stripe');
        Site_Configuration__c site = PayForceTestDataFactory.siteConfig(m);
        update new Site_Configuration__c(Id = site.Id, Site_URL__c = 'gatewayforce-test.my.site.com');
        PayForceGatewayMock mock = new PayForceGatewayMock(200, sessionJson('cs_test_never'));
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        String refused;
        try {
            PayForceRecurringPaymentService.startRecurringPayment(
                null, 20, 'USD', 'Monthly', 'desc', 'nobody@example.com', 'Community'
            );
            Assert.fail('A Community link nobody can open must be refused, not emailed.');
        } catch (AuraHandledException e) {
            refused = e.getMessage();
        }
        Test.stopTest();

        Assert.isTrue(refused.contains('Community user'), 'The merchant is told what to do about it: ' + refused);
        Assert.areEqual(0, mock.callCount, 'Refused before the callout - no orphaned Stripe Checkout Session.');
        Assert.areEqual(0, [SELECT COUNT() FROM Recurring_Payment__c]);
        Assert.areEqual(0, [SELECT COUNT() FROM Payment_Request__c]);
    }

    /** With no Experience Cloud site configured, Community falls back to exactly the Guest delivery. */
    @IsTest
    static void aCommunityRecipientWithNoSiteConfiguredFallsBackToStripesUrl() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        PayForceTestDataFactory.gateway(m, true, 'Stripe');
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, sessionJson('cs_test_nosite')));

        Test.startTest();
        PayForceRecurringPaymentService.RecurringPaymentResult result = PayForceRecurringPaymentService.startRecurringPayment(
            null, 15, 'USD', 'Monthly', 'desc', 'payer@example.com', 'Community'
        );
        Test.stopTest();

        Assert.areEqual('https://checkout.stripe.com/pay/cs_test_nosite', result.checkoutUrl,
            'No site configured is the same reason PayForceLinkService.checkoutUrl falls back - there is nowhere GatewayForce-hosted to send anyone.');
        Payment_Link__c link = [SELECT Recipient_User_Type__c FROM Payment_Link__c WHERE Id = :result.paymentLinkId];
        Assert.areEqual('Community', link.Recipient_User_Type__c, 'The audience is recorded regardless of whether delivery could use it.');
    }

    /** Guest is untouched: same URL, same recipient type, whether or not a site is configured. */
    @IsTest
    static void aGuestRecipientIsUnaffectedByASiteBeingConfigured() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        PayForceTestDataFactory.gateway(m, true, 'Stripe');
        Site_Configuration__c site = PayForceTestDataFactory.siteConfig(m);
        update new Site_Configuration__c(Id = site.Id, Site_URL__c = 'gatewayforce-test.my.site.com');
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, sessionJson('cs_test_guest')));

        Test.startTest();
        PayForceRecurringPaymentService.RecurringPaymentResult result = PayForceRecurringPaymentService.startRecurringPayment(
            null, 15, 'USD', 'Monthly', 'desc', 'payer@example.com', 'Guest'
        );
        Test.stopTest();

        Assert.areEqual('https://checkout.stripe.com/pay/cs_test_guest', result.checkoutUrl);
        Payment_Link__c link = [SELECT Recipient_User_Type__c, Site_Configuration__c FROM Payment_Link__c WHERE Id = :result.paymentLinkId];
        Assert.areEqual('Guest', link.Recipient_User_Type__c);
        Assert.isNull(link.Site_Configuration__c);
    }

    /**
     * The copy the payer actually reads. Recurring_Payment__c.Checkout_Url__c stays authoritative,
     * but nothing shares that object to a Customer Community licence - see getRecurringCheckoutUrl.
     */
    @IsTest
    static void theLinkCarriesTheStripeCheckoutUrlTheRecurringPaymentDoes() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        PayForceTestDataFactory.gateway(m, true, 'Stripe');
        Site_Configuration__c site = PayForceTestDataFactory.siteConfig(m);
        update new Site_Configuration__c(Id = site.Id, Site_URL__c = 'gatewayforce-test.my.site.com');
        payerAccountFor('carried@example.com');
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, sessionJson('cs_test_carried')));

        Test.startTest();
        PayForceRecurringPaymentService.RecurringPaymentResult result = PayForceRecurringPaymentService.startRecurringPayment(
            null, 30, 'USD', 'Monthly', 'desc', 'carried@example.com', 'Community'
        );
        Test.stopTest();

        Payment_Link__c link = [SELECT Checkout_Url__c FROM Payment_Link__c WHERE Id = :result.paymentLinkId];
        Recurring_Payment__c recurring = [SELECT Checkout_Url__c FROM Recurring_Payment__c WHERE Id = :result.recurringPaymentId];
        Assert.areEqual('https://checkout.stripe.com/pay/cs_test_carried', link.Checkout_Url__c);
        Assert.areEqual(recurring.Checkout_Url__c, link.Checkout_Url__c, 'Same URL, on the row the payer can read.');

        Assert.areEqual(
            'https://checkout.stripe.com/pay/cs_test_carried',
            PayForceRecurringPaymentService.getRecurringCheckoutUrl('cs_test_carried'),
            'And that is what Pay Securely hands back.'
        );
    }

    // ------------------------------------------------------------------ getRecurringCheckoutUrl

    @IsTest
    static void getRecurringCheckoutUrlReturnsTheStoredUrlForAPendingSubscription() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        linkCarrying(m, 'cs_test_pending', 'https://checkout.stripe.com/pay/cs_test_pending');

        Test.startTest();
        String url = PayForceRecurringPaymentService.getRecurringCheckoutUrl('cs_test_pending');
        Test.stopTest();

        Assert.areEqual('https://checkout.stripe.com/pay/cs_test_pending', url);
    }

    @IsTest
    static void getRecurringCheckoutUrlRefusesASubscriptionThatIsAlreadyActive() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        // Spent, not Pending: what PayForceRecurringWebhookEventHandler.applyCheckoutCompleted does to
        // the link once Stripe confirms the subscription started. The payer cannot see
        // Recurring_Payment__c.Status__c, so this is where "already set up" is now recorded.
        Payment_Link__c link = linkCarrying(m, 'cs_test_active', 'https://checkout.stripe.com/pay/cs_test_active');
        update new Payment_Link__c(Id = link.Id, Use_Count__c = 1);

        Test.startTest();
        String refused;
        try {
            PayForceRecurringPaymentService.getRecurringCheckoutUrl('cs_test_active');
            Assert.fail('An already-active subscription must not hand back a stale checkout URL.');
        } catch (AuraHandledException e) {
            refused = e.getMessage();
        }
        Test.stopTest();

        Assert.isNotNull(refused);
    }

    @IsTest
    static void getRecurringCheckoutUrlRefusesAnUnknownToken() {
        Test.startTest();
        String refused;
        try {
            PayForceRecurringPaymentService.getRecurringCheckoutUrl('cs_does_not_exist');
            Assert.fail('Expected an AuraHandledException for a token matching no Payment_Link__c.');
        } catch (AuraHandledException e) {
            refused = e.getMessage();
        }
        Test.stopTest();

        Assert.isNotNull(refused);
    }

    /**
     * A token whose subscription exists but whose link the caller cannot reach is refused in the
     * payer's own words, not with "no longer exists": to them it is an access problem, and telling
     * them otherwise sends them to the wrong person for help. Same reasoning, same wording, as
     * PayForceCheckoutController.NO_ACCESS_MESSAGE.
     */
    @IsTest
    static void getRecurringCheckoutUrlRefusesATokenWithNoLinkBehindIt() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        // A subscription with no link at all: nothing for the sharing set to have shared, and
        // nothing for the payer to be holding.
        insert new Recurring_Payment__c(
            Merchant__c = m.Id, Frequency__c = 'Monthly', Status__c = 'Pending Setup', Amount__c = 15,
            Currency__c = 'USD', Stripe_Checkout_Session_Id__c = 'cs_test_unlinked',
            Checkout_Url__c = 'https://checkout.stripe.com/pay/cs_test_unlinked'
        );

        Test.startTest();
        String refused;
        try {
            PayForceRecurringPaymentService.getRecurringCheckoutUrl('cs_test_unlinked');
            Assert.fail('The link is the access check - a subscription alone must not hand back its URL.');
        } catch (AuraHandledException e) {
            refused = e.getMessage();
        }
        Test.stopTest();

        Assert.isTrue(
            refused.contains('not available to the account you are signed in with'),
            'Expected the payer-facing no-access wording, got: ' + refused
        );
    }

    @IsTest
    static void getRecurringCheckoutUrlRefusesABlankToken() {
        Test.startTest();
        String refused;
        try {
            PayForceRecurringPaymentService.getRecurringCheckoutUrl('   ');
            Assert.fail('Expected an AuraHandledException for a blank token.');
        } catch (AuraHandledException e) {
            refused = e.getMessage();
        }
        Test.stopTest();

        Assert.isNotNull(refused);
    }

    /**
     * The Stripe callout happens before any DML - see the ORDER OF OPERATIONS note on
     * startRecurringPayment - so a session Stripe refuses to open leaves nothing behind at all,
     * exactly like PayForceCheckoutController.startCheckout leaves no trace of a session Stripe
     * never opened.
     */
    @IsTest
    static void aFailedCheckoutSessionCreatesNoRecordsAndThrows() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        PayForceTestDataFactory.gateway(m, true, 'Stripe');
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(400, '{"error":{"message":"Card declined."}}'));

        Test.startTest();
        try {
            PayForceRecurringPaymentService.startRecurringPayment(
                null, 25, 'USD', 'Monthly', 'desc', 'payer@example.com', null
            );
            Assert.fail('Expected an AuraHandledException when Stripe cannot open the session.');
        } catch (AuraHandledException e) {
            Assert.isTrue(true);
        }
        Test.stopTest();

        Assert.areEqual(0, [SELECT COUNT() FROM Recurring_Payment__c]);
        Assert.areEqual(0, [SELECT COUNT() FROM Payment_Request__c]);
    }

    // ------------------------------------------------------------------ cancelRecurringPayment

    @IsTest
    static void cancellingWithNoSubscriptionIdSkipsTheCalloutEntirely() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Recurring_Payment__c recurring = new Recurring_Payment__c(
            Merchant__c = m.Id,
            Frequency__c = 'Monthly',
            Status__c = 'Pending Setup',
            Amount__c = 10,
            Currency__c = 'USD'
        );
        insert recurring;

        PayForceGatewayMock mock = new PayForceGatewayMock(200, subscriptionJson('sub_unused'));
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceRecurringPaymentService.cancelRecurringPayment(recurring.Id);
        Test.stopTest();

        Assert.areEqual(0, mock.callCount, 'A subscription that never finished Checkout has nothing on Stripe to cancel.');
        Recurring_Payment__c updated = [SELECT Status__c, Cancelled_Date__c FROM Recurring_Payment__c WHERE Id = :recurring.Id];
        Assert.areEqual('Cancelled', updated.Status__c);
        Assert.areEqual(Date.today(), updated.Cancelled_Date__c);
    }

    @IsTest
    static void cancellingAnActiveSubscriptionCallsStripe() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        PayForceTestDataFactory.gateway(m, true, 'Stripe');
        Recurring_Payment__c recurring = new Recurring_Payment__c(
            Merchant__c = m.Id,
            Frequency__c = 'Monthly',
            Status__c = 'Active',
            Amount__c = 10,
            Currency__c = 'USD',
            Stripe_Subscription_Id__c = 'sub_test_active'
        );
        insert recurring;

        PayForceGatewayMock mock = new PayForceGatewayMock(200, subscriptionJson('sub_test_active'));
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceRecurringPaymentService.cancelRecurringPayment(recurring.Id);
        Test.stopTest();

        Assert.areEqual(1, mock.callCount);
        Assert.areEqual('DELETE', mock.lastRequest.getMethod());
        Recurring_Payment__c updated = [SELECT Status__c, Cancelled_Date__c FROM Recurring_Payment__c WHERE Id = :recurring.Id];
        Assert.areEqual('Cancelled', updated.Status__c);
        Assert.areEqual(Date.today(), updated.Cancelled_Date__c);
    }

    @IsTest
    static void cancellingAnUnknownRecordThrows() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Recurring_Payment__c recurring = new Recurring_Payment__c(
            Merchant__c = m.Id, Frequency__c = 'Monthly', Status__c = 'Pending Setup', Amount__c = 10, Currency__c = 'USD'
        );
        insert recurring;
        Id doomedId = recurring.Id;
        delete recurring;

        try {
            PayForceRecurringPaymentService.cancelRecurringPayment(doomedId);
            Assert.fail('Expected an AuraHandledException for a record that no longer exists.');
        } catch (AuraHandledException e) {
            Assert.isTrue(true);
        }
    }

    @IsTest
    static void cancellingWithNoIdThrows() {
        try {
            PayForceRecurringPaymentService.cancelRecurringPayment(null);
            Assert.fail('Expected an AuraHandledException for a null id.');
        } catch (AuraHandledException e) {
            Assert.isTrue(true);
        }
    }
}