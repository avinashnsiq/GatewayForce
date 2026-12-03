/**
 * Tests for PayForceLinkService.
 *
 * A payment link is a bearer credential handed to a stranger, so the tests that matter most are
 * about the token: that it is unpredictable, that it is unique per link, and that the URL a payer
 * receives actually carries it. The rest is bookkeeping.
 */
@IsTest
private class PayForceLinkServiceTest {

    /**
     * A merchant fully ready to raise a link: an active gateway and an active site, since
     * getLinkContext now blocks on either being missing (see the site-readiness check this test
     * class's own contextReportsTheMerchantAndALiveGateway asserts against).
     */
    private static Merchant__c merchantWithGateway() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        PayForceTestDataFactory.gateway(m, true);
        PayForceTestDataFactory.siteConfig(m);
        return m;
    }

    // ------------------------------------------------------------------ context

    @IsTest
    static void contextReportsTheMerchantAndALiveGateway() {
        merchantWithGateway();

        Test.startTest();
        PayForceLinkService.LinkContext ctx = PayForceLinkService.getLinkContext(null);
        Test.stopTest();

        Assert.isNotNull(ctx.merchantId, 'A merchant exists, so one should be resolved.');
        Assert.isTrue(ctx.gatewayReady, 'The merchant has an active connection.');
        Assert.isNull(ctx.blocker, 'Nothing should be blocking: ' + ctx.blocker);
        Assert.areEqual('USD', ctx.currencyCode, 'The service default currency is reported.');
    }

    @IsTest
    static void contextBlocksWhenNoGatewayIsActive() {
        // A merchant with no connection at all cannot take money, and the card must say so before
        // offering a button rather than failing at the end.
        PayForceTestDataFactory.merchant();

        Test.startTest();
        PayForceLinkService.LinkContext ctx = PayForceLinkService.getLinkContext(null);
        Test.stopTest();

        Assert.isFalse(ctx.gatewayReady, 'There is no active connection.');
        Assert.isNotNull(ctx.blocker, 'The reason has to reach the user.');
        Assert.isTrue(ctx.blocker.contains('gateway'), 'The blocker should name the problem: ' + ctx.blocker);
    }

    @IsTest
    static void contextReadsTheNameOffTheSourceRecord() {
        merchantWithGateway();
        Account a = new Account(Name = 'Edge Communications Test');
        insert a;

        Test.startTest();
        PayForceLinkService.LinkContext ctx = PayForceLinkService.getLinkContext(a.Id);
        Test.stopTest();

        Assert.areEqual('Edge Communications Test', ctx.recordName, 'The card shows what it is raising against.');
    }

    @IsTest
    static void contextLeavesTheAmountBlankWithoutAMapping() {
        merchantWithGateway();
        Account a = new Account(Name = 'No Mapping Co');
        insert a;

        Test.startTest();
        PayForceLinkService.LinkContext ctx = PayForceLinkService.getLinkContext(a.Id);
        Test.stopTest();

        // Guessing at a currency field by name is how a link ends up asking for the wrong number.
        Assert.isNull(ctx.suggestedAmount, 'With no object mapping the amount must be left for the user.');
        Assert.isNull(ctx.suggestedAmountSource, 'Nothing to attribute the amount to.');
    }

    /** The Config Hub's Email mapping is what Send To defaults from when a link is raised off a record. */
    @IsTest
    static void contextDefaultsTheRecipientFromAnEmailMapping() {
        merchantWithGateway();
        PayForceObjectMappingService.saveMapping(null, 'Contact', 'MailingLatitude', 'Email', true);
        // A literal `new Contact(...)` fails here on this org's required custom field - see the
        // note on PayForceTestDataFactory.payerAccount for why the factory builds it instead.
        PayForceTestDataFactory.payerAccount('payer@example.com');
        Contact c = [SELECT Id FROM Contact WHERE Email = 'payer@example.com' LIMIT 1];

        Test.startTest();
        PayForceLinkService.LinkContext ctx = PayForceLinkService.getLinkContext(c.Id);
        Test.stopTest();

        Assert.areEqual(
            new List<String>{ 'payer@example.com' }, ctx.defaultRecipients,
            'Send To should default to the address the Email mapping points at.'
        );
    }

    /**
     * A mapping saved before the Email mapping replaced the general-purpose Reference field can
     * still point at something that is not an address - Name, an invoice number field, and so on.
     * Reading it into Send To regardless would drop a non-address into a required email box.
     */
    @IsTest
    static void contextIgnoresAReferenceFieldThatIsNotAnEmailAddress() {
        merchantWithGateway();
        PayForceObjectMappingService.saveMapping(null, 'Account', 'AnnualRevenue', 'Name', true);
        Account a = new Account(Name = 'Not An Address');
        insert a;

        Test.startTest();
        PayForceLinkService.LinkContext ctx = PayForceLinkService.getLinkContext(a.Id);
        Test.stopTest();

        Assert.isTrue(ctx.defaultRecipients.isEmpty(), 'A non-address value must never default into Send To.');
    }

    // ------------------------------------------------------------------ generate

    @IsTest
    static void generateCreatesARequestAndAnActiveLink() {
        merchantWithGateway();

        Test.startTest();
        PayForceLinkService.GeneratedLink g =
            PayForceLinkService.generateLink(null, 42.50, 'USD', 7, null, 'Invoice 1042', null);
        Test.stopTest();

        Assert.isNotNull(g.paymentRequestId, 'A request records what is owed.');
        Assert.isNotNull(g.paymentLinkId, 'A link records one way of asking for it.');
        Assert.areEqual(42.50, g.amount, 'The amount travels through unchanged.');

        Payment_Request__c request = [
            SELECT Amount__c, Status__c, Message__c FROM Payment_Request__c WHERE Id = :g.paymentRequestId
        ];
        Assert.areEqual(42.50, request.Amount__c, 'The request holds the amount.');
        Assert.areEqual('Invoice 1042', request.Message__c, 'The message reaches the payer.');

        Payment_Link__c link = [
            SELECT Link_Token__c, Link_Token_URL__c, Status__c, Use_Count__c, Max_Allowed_Uses__c, Expiry_Date__c
            FROM Payment_Link__c WHERE Id = :g.paymentLinkId
        ];
        Assert.areEqual('Active', link.Status__c, 'A fresh link is usable.');
        Assert.areEqual(0, link.Use_Count__c, 'Nobody has paid yet.');
        Assert.areEqual(1, link.Max_Allowed_Uses__c, 'One link, one payment.');
        Assert.isTrue(link.Expiry_Date__c > System.now(), 'The link has not expired the moment it was made.');
    }

    @IsTest
    static void theTokenIsLongUnpredictableAndInTheUrl() {
        merchantWithGateway();

        Test.startTest();
        PayForceLinkService.GeneratedLink a =
            PayForceLinkService.generateLink(null, 10, 'USD', 7, null, null, null);
        PayForceLinkService.GeneratedLink b =
            PayForceLinkService.generateLink(null, 10, 'USD', 7, null, null, null);
        Test.stopTest();

        // 256 bits as hex. Anything shorter or derived from the record would be worth guessing at.
        Assert.areEqual(64, a.token.length(), 'The token should be 32 bytes of hex.');
        Assert.isTrue(Pattern.matches('^[0-9a-f]{64}$', a.token), 'Expected lowercase hex, got ' + a.token);
        Assert.areNotEqual(a.token, b.token, 'Two links raised together must not share a token.');
        Assert.isTrue(a.url.contains(a.token), 'The URL the payer receives has to carry the token.');
    }

    @IsTest
    static void expiryFollowsTheRequestedWindow() {
        merchantWithGateway();

        Test.startTest();
        PayForceLinkService.GeneratedLink short0 =
            PayForceLinkService.generateLink(null, 10, 'USD', 1, null, null, null);
        PayForceLinkService.GeneratedLink long0 =
            PayForceLinkService.generateLink(null, 10, 'USD', 30, null, null, null);
        Test.stopTest();

        Assert.isTrue(long0.expiresOn > short0.expiresOn, 'Thirty days must outlast one.');
        Assert.isTrue(short0.expiresOn < System.now().addDays(2), 'A one day link should not last two.');
    }

    @IsTest
    static void aBlankValidityFallsBackToTheDefault() {
        merchantWithGateway();

        Test.startTest();
        PayForceLinkService.GeneratedLink g =
            PayForceLinkService.generateLink(null, 10, 'USD', null, null, null, null);
        Test.stopTest();

        Assert.isTrue(g.expiresOn > System.now().addDays(6), 'The default window is a week.');
        Assert.isTrue(g.expiresOn < System.now().addDays(8), 'The default window is a week, not more.');
    }

    @IsTest
    static void zeroDaysRaisesALinkThatNeverExpires() {
        merchantWithGateway();

        Test.startTest();
        PayForceLinkService.GeneratedLink g =
            PayForceLinkService.generateLink(null, 10, 'USD', 0, null, null, null);
        Test.stopTest();

        /*
         * Zero is the card's "No limit" chip, and it has to mean something different from null.
         * Before this, both fell through to the seven day default, so a user who chose No limit got
         * a link that quietly died in a week - the UI said one thing and the record said another.
         */
        Assert.isNull(g.expiresOn, 'No limit must actually mean no expiry.');
        Payment_Link__c link = [SELECT Expiry_Date__c, Max_Allowed_Uses__c FROM Payment_Link__c WHERE Id = :g.paymentLinkId];
        Assert.isNull(link.Expiry_Date__c, 'And the record must carry no expiry either.');
        // The thing that still bounds it. A bearer link with no expiry would be a poor credential
        // if it were also reusable; it is not.
        Assert.areEqual(1, link.Max_Allowed_Uses__c.intValue(), 'A no-expiry link is still single use.');
    }

    @IsTest
    static void aNegativeValidityStillFallsBackToTheDefault() {
        merchantWithGateway();

        Test.startTest();
        PayForceLinkService.GeneratedLink g =
            PayForceLinkService.generateLink(null, 10, 'USD', -3, null, null, null);
        Test.stopTest();

        // Nonsense is not a choice. Only a deliberate zero buys a link with no expiry.
        Assert.isNotNull(g.expiresOn, 'A negative window is a caller who chose nothing.');
        Assert.isTrue(g.expiresOn > System.now().addDays(6), 'So it gets the default week.');
    }

    @IsTest
    static void aBlankCurrencyFallsBackToTheDefault() {
        merchantWithGateway();

        Test.startTest();
        PayForceLinkService.GeneratedLink g =
            PayForceLinkService.generateLink(null, 10, null, 7, null, null, null);
        Test.stopTest();

        Assert.areEqual('USD', g.currencyCode, 'A missing currency must not produce a link with none.');
    }

    @IsTest
    static void theSourceRecordIsRememberedOnTheRequest() {
        merchantWithGateway();
        Account a = new Account(Name = 'Source Record Co');
        insert a;

        Test.startTest();
        PayForceLinkService.GeneratedLink g =
            PayForceLinkService.generateLink(a.Id, 10, 'USD', 7, null, null, null);
        Test.stopTest();

        Payment_Request__c request = [
            SELECT Related_Record_Id__c FROM Payment_Request__c WHERE Id = :g.paymentRequestId
        ];
        Assert.areEqual(String.valueOf(a.Id), request.Related_Record_Id__c,
            'The request should point back at what it was raised from.');
    }

    // ------------------------------------------------------------------ related requests

    /**
     * Raises a request against the supplied record, the way generateLink does. Related_Record_Id__c
     * is set here rather than in the factory because the factory builds requests for the checkout
     * tests, which do not care where an ask came from.
     */
    private static Payment_Request__c requestAgainst(Merchant__c m, String relatedRecordId, Decimal amount) {
        Payment_Request__c pr = PayForceTestDataFactory.request(m, amount);
        update new Payment_Request__c(Id = pr.Id, Related_Record_Id__c = relatedRecordId);
        return pr;
    }

    /** Settles a request with a payment, which is what a completed checkout does. */
    private static Payment__c settle(
        Payment_Request__c pr, Merchant__c m, Gateway_Connection__c gc, Decimal amount, String status
    ) {
        Payment__c p = PayForceTestDataFactory.payment(m, gc, amount, status);
        update new Payment_Request__c(Id = pr.Id, Payment__c = p.Id, Status__c = 'Paid');
        return p;
    }

    @IsTest
    static void relatedRequestsReturnWhatWasAskedAgainstTheRecord() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Gateway_Connection__c gc = PayForceTestDataFactory.gateway(m, true);
        Account a = new Account(Name = 'Asked Twice Co');
        insert a;
        settle(requestAgainst(m, String.valueOf(a.Id), 60), m, gc, 60, 'Captured');
        requestAgainst(m, String.valueOf(a.Id), 40);

        Test.startTest();
        List<PayForceLinkService.RelatedRequest> rows = PayForceLinkService.getRelatedRequests(a.Id);
        Test.stopTest();

        Assert.areEqual(2, rows.size(), 'Both requests raised against the record belong in the tab.');
        for (PayForceLinkService.RelatedRequest row : rows) {
            Assert.isNotNull(row.id, 'A row without an id cannot be keyed in the template.');
            Assert.isNotNull(row.amount, 'The amount is the whole reason the row is shown.');
            Assert.isNotNull(row.requestStatus, 'Where the ask stands is always known.');
        }
    }

    @IsTest
    static void anUnpaidRequestStillAppearsAndCarriesNoPaymentStatus() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Account a = new Account(Name = 'Never Paid Co');
        insert a;
        requestAgainst(m, String.valueOf(a.Id), 40);

        Test.startTest();
        List<PayForceLinkService.RelatedRequest> rows = PayForceLinkService.getRelatedRequests(a.Id);
        Test.stopTest();

        // The whole reason the tab reads requests rather than payments: an ask nobody answered is
        // exactly the row somebody opening this tab is looking for.
        Assert.areEqual(1, rows.size(), 'An unpaid ask is still an ask.');
        Assert.areEqual('Sent', rows[0].requestStatus, 'The request status is where it stands.');
        Assert.isNull(rows[0].paymentStatus, 'Nothing was paid, so there is no payment status to claim.');
        Assert.isNull(rows[0].paymentId, 'And no payment to point at.');
    }

    @IsTest
    static void thePaymentStatusIsReadThroughTheRequest() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Gateway_Connection__c gc = PayForceTestDataFactory.gateway(m, true);
        Account a = new Account(Name = 'Declined Co');
        insert a;
        Payment__c p = settle(requestAgainst(m, String.valueOf(a.Id), 80), m, gc, 80, 'Failed');

        Test.startTest();
        List<PayForceLinkService.RelatedRequest> rows = PayForceLinkService.getRelatedRequests(a.Id);
        Test.stopTest();

        Assert.areEqual(1, rows.size(), 'One request was raised.');
        PayForceLinkService.RelatedRequest row = rows[0];
        // The Status column shows this, not the request's own 'Paid'.
        Assert.areEqual('Failed', row.paymentStatus, 'The Status column reports what the money did.');
        Assert.areEqual(p.Id, row.paymentId, 'And points at the payment it read that from.');
        Assert.areEqual('Credit Card', row.methodType, 'How it was attempted.');
        Assert.areEqual('USD', row.currencyCode, 'An amount without its currency is not a figure.');
        // The difference between "Failed" and "Failed: card declined" is the point of the sub-line.
        Assert.isNotNull(row.failureReason, 'A decline has to say why.');
    }

    @IsTest
    static void relatedRequestsIgnoreRequestsRaisedAgainstOtherRecords() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        List<Account> accounts = new List<Account>{
            new Account(Name = 'Mine Co'),
            new Account(Name = 'Somebody Else Co')
        };
        insert accounts;
        requestAgainst(m, String.valueOf(accounts[0].Id), 25);
        requestAgainst(m, String.valueOf(accounts[1].Id), 25);

        Test.startTest();
        List<PayForceLinkService.RelatedRequest> rows = PayForceLinkService.getRelatedRequests(accounts[0].Id);
        Test.stopTest();

        // The filter is a text comparison, not a lookup. Getting it wrong would show one customer
        // another customer's requests on their own record page.
        Assert.areEqual(1, rows.size(), 'Only this record\'s requests may appear.');
        Assert.areEqual(25, rows[0].amount.intValue(), 'And it must be the right one.');
    }

    @IsTest
    static void relatedRequestsMatchTheFifteenCharacterIdForm() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Account a = new Account(Name = 'Short Id Co');
        insert a;
        // What a value that arrived from a URL or a data load looks like. The record is the same one.
        requestAgainst(m, String.valueOf(a.Id).left(15), 15);

        Test.startTest();
        List<PayForceLinkService.RelatedRequest> rows = PayForceLinkService.getRelatedRequests(a.Id);
        Test.stopTest();

        Assert.areEqual(1, rows.size(),
            'A 15-character id is the same record, and a tab that shows nothing reads as never asked.');
    }

    @IsTest
    static void aGeneratedLinkIsImmediatelyVisibleInTheTab() {
        merchantWithGateway();
        Account a = new Account(Name = 'Raised Here Co');
        insert a;

        Test.startTest();
        PayForceLinkService.generateLink(a.Id, 55, 'USD', 7, null, null, null);
        List<PayForceLinkService.RelatedRequest> rows = PayForceLinkService.getRelatedRequests(a.Id);
        Test.stopTest();

        // generateLink stamps Related_Record_Id__c on the request, so the tab and the form agree
        // without anything else having to run in between.
        Assert.areEqual(1, rows.size(), 'A link raised on this record must show up in its own tab.');
        Assert.areEqual(55, rows[0].amount.intValue(), 'For the amount that was asked.');
        Assert.isNull(rows[0].paymentStatus, 'Raising a link does not move money.');
    }

    @IsTest
    static void relatedRequestsAreEmptyRatherThanNullWithoutARecord() {
        PayForceTestDataFactory.merchant();

        Test.startTest();
        List<PayForceLinkService.RelatedRequest> rows = PayForceLinkService.getRelatedRequests(null);
        Test.stopTest();

        // The card is exposed on App pages too, where there is no record id at all. An empty list
        // renders the empty state; a null would break the tab.
        Assert.isNotNull(rows, 'No record is not an error.');
        Assert.isTrue(rows.isEmpty(), 'Nothing to show without a record.');
    }

    @IsTest
    static void theCurrencyFallsBackToTheMerchantDefaultBeforeAnyoneHasPaid() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Account a = new Account(Name = 'No Payment Yet Co');
        insert a;
        requestAgainst(m, String.valueOf(a.Id), 30);

        Test.startTest();
        List<PayForceLinkService.RelatedRequest> rows = PayForceLinkService.getRelatedRequests(a.Id);
        Test.stopTest();

        // Payment_Request__c has no currency field of its own, so an unpaid row has to get one from
        // somewhere. A blank currency turns a figure into a bare number.
        Assert.areEqual(1, rows.size(), 'One request was raised.');
        Assert.isNotNull(rows[0].currencyCode, 'A row must never show an amount with no currency.');
    }

    // ------------------------------------------------------------------ refusals

    @IsTest
    static void aZeroAmountIsRefused() {
        merchantWithGateway();

        Test.startTest();
        try {
            PayForceLinkService.generateLink(null, 0, 'USD', 7, null, null, null);
            Assert.fail('A link asking for nothing should not be raised.');
        } catch (AuraHandledException e) {
            // expected
        }
        Test.stopTest();
    }

    @IsTest
    static void aNegativeAmountIsRefused() {
        merchantWithGateway();

        Test.startTest();
        try {
            PayForceLinkService.generateLink(null, -25, 'USD', 7, null, null, null);
            Assert.fail('A negative amount is not a payment request.');
        } catch (AuraHandledException e) {
            // expected
        }
        Test.stopTest();
    }

    @IsTest
    static void anAmountOverTheMappedRecordsOwnBalanceIsRefused() {
        merchantWithGateway();
        PayForceObjectMappingService.saveMapping(null, 'Account', 'AnnualRevenue', null, true);
        Account target = new Account(Name = 'Balance Guard Test Account', AnnualRevenue = 100);
        insert target;

        Test.startTest();
        try {
            PayForceLinkService.generateLink(target.Id, 150, 'USD', 7, null, null, null);
            Assert.fail('150 is more than the 100 this account still shows as owed.');
        } catch (AuraHandledException e) {
            // expected
        }
        Test.stopTest();

        Assert.areEqual(0, [SELECT COUNT() FROM Payment_Request__c WHERE Related_Record_Id__c = :String.valueOf(target.Id)],
            'A refused link must write nothing.');
    }

    @IsTest
    static void anAmountAtOrUnderTheMappedRecordsOwnBalanceIsAllowed() {
        merchantWithGateway();
        PayForceObjectMappingService.saveMapping(null, 'Account', 'AnnualRevenue', null, true);
        Account target = new Account(Name = 'Balance Guard Ok Account', AnnualRevenue = 100);
        insert target;

        Test.startTest();
        PayForceLinkService.GeneratedLink link = PayForceLinkService.generateLink(target.Id, 100, 'USD', 7, null, null, null);
        Test.stopTest();

        Assert.areEqual(100, link.amount, 'Exactly the balance owed is allowed, not just strictly less.');
    }

    @IsTest
    static void aRecordWithNoMappingHasNoBalanceToCheckAgainst() {
        merchantWithGateway();
        Account target = new Account(Name = 'No Mapping Balance Account');
        insert target;
        // Deliberately no PayForceObjectMappingService.saveMapping call for Account.

        Test.startTest();
        PayForceLinkService.GeneratedLink link = PayForceLinkService.generateLink(target.Id, 999999, 'USD', 7, null, null, null);
        Test.stopTest();

        Assert.areEqual(999999, link.amount, 'With nothing mapped there is nothing to refuse against.');
    }

    @IsTest
    static void withNoMerchantThereIsNothingToRaiseAgainst() {
        Test.startTest();
        try {
            PayForceLinkService.generateLink(null, 10, 'USD', 7, null, null, null);
            Assert.fail('Without a merchant there is no account for the money to reach.');
        } catch (AuraHandledException e) {
            // expected
        }
        Test.stopTest();
    }

    // ------------------------------------------------------------------ delivery

    @IsTest
    static void nothingIsSentWhenNobodyIsNamed() {
        merchantWithGateway();

        Test.startTest();
        PayForceLinkService.GeneratedLink g =
            PayForceLinkService.generateLink(null, 10, 'USD', 7, new List<String>(), null, null);
        Test.stopTest();

        Assert.isTrue(g.sentTo.isEmpty(), 'No recipients means no delivery.');
        Assert.isTrue(g.deliveryNote.contains('Copy the link'), 'The user should be told to share it themselves.');
    }

    @IsTest
    static void anAddressWithoutAnAtSignIsNotTreatedAsAnAddress() {
        merchantWithGateway();

        Test.startTest();
        PayForceLinkService.GeneratedLink g = PayForceLinkService.generateLink(
            null, 10, 'USD', 7, new List<String>{ 'not-an-address', '   ' }, null, null
        );
        Test.stopTest();

        Assert.isTrue(g.sentTo.isEmpty(), 'Rubbish in the recipient box must not count as a recipient.');
        Assert.isNotNull(g.deliveryNote, 'The user has to learn nothing went out.');
        // The link itself still exists: a bad address is no reason to lose the work.
        Assert.isNotNull(g.paymentLinkId, 'The link survives a delivery problem.');
    }

    @IsTest
    static void theLinkSurvivesEvenIfDeliveryFails() {
        merchantWithGateway();

        Test.startTest();
        PayForceLinkService.GeneratedLink g = PayForceLinkService.generateLink(
            null, 10, 'USD', 7, new List<String>{ 'payer@example.invalid' }, 'Please pay', null
        );
        Test.stopTest();

        // Whether the platform actually sends in a test context is not the point. The point is that
        // the link is committed first, so a send failure can never leave a link that resolves to
        // nothing, and the caller always learns which way it went.
        Assert.isNotNull(g.paymentLinkId, 'The link is saved before anything is sent.');
        Assert.isNotNull(g.deliveryNote, 'The outcome of the send is always reported.');
        Assert.isNotNull([SELECT Id FROM Payment_Link__c WHERE Id = :g.paymentLinkId LIMIT 1], 'The link is real.');
    }

    // ------------------------------------------------------------------ resend

    /** The whole point: resending must never look like a second link was raised. */
    @IsTest
    static void resendingCreatesNoNewRequestOrLink() {
        merchantWithGateway();
        PayForceLinkService.GeneratedLink g = PayForceLinkService.generateLink(
            null, 25, 'USD', 7, new List<String>{ 'payer@example.invalid' }, 'Invoice 9', null
        );
        Integer requestsBefore = [SELECT COUNT() FROM Payment_Request__c];
        Integer linksBefore = [SELECT COUNT() FROM Payment_Link__c];

        Test.startTest();
        String note = PayForceLinkService.resendLink(
            g.paymentRequestId, new List<String>{ 'payer@example.invalid' }
        );
        Test.stopTest();

        Assert.areEqual(requestsBefore, [SELECT COUNT() FROM Payment_Request__c],
            'A resend must not raise a second request.');
        Assert.areEqual(linksBefore, [SELECT COUNT() FROM Payment_Link__c],
            'A resend must not mint a second link.');
        Assert.isNotNull(note, 'The outcome of the resend is always reported.');
    }

    @IsTest
    static void resendingAnUnknownRequestIsRefused() {
        merchantWithGateway();

        Test.startTest();
        String refused;
        try {
            PayForceLinkService.resendLink(null, new List<String>{ 'payer@example.invalid' });
            Assert.fail('There is nothing to resend without a request to resend it for.');
        } catch (AuraHandledException e) {
            refused = 'refused';
        }
        Test.stopTest();

        Assert.areEqual('refused', refused, 'A blank request id is refused rather than guessed at.');
    }

    // ------------------------------------------------------------------ generateEmiLink

    /**
     * An EMI link is an ordinary link carrying a repayment plan, and the point of these tests is
     * the "ordinary" half as much as the plan: the token, the expiry, the audience handling and
     * the delivery all come from the same code path generateLink uses, so anything that regressed
     * there would show up here too.
     */
    @IsTest
    static void generateEmiLinkStampsTheQuotedPlanOnTheRequest() {
        merchantWithGateway();

        Test.startTest();
        PayForceLinkService.GeneratedLink out = PayForceLinkService.generateEmiLink(
            null, 200000, 'USD', 7, new List<String>(), 'Invoice 1042', 'Guest', 12, 14, false
        );
        Test.stopTest();

        Payment_Request__c request = [
            SELECT Amount__c, Payment_Type__c, EMI_Principal_Amount__c, EMI_Months__c,
                   EMI_Interest_Rate__c, EMI_Monthly_Amount__c, EMI_Total_Payable__c, EMI_No_Cost__c
            FROM Payment_Request__c
            WHERE Id = :out.paymentRequestId
        ];
        Assert.areEqual('EMI', request.Payment_Type__c, 'What separates this from a Generate Link request.');
        Assert.areEqual(215489.08, request.Amount__c,
            'The link is raised for the total payable - interest included - because that is what it collects.');
        Assert.areEqual(200000.00, request.EMI_Principal_Amount__c,
            'And the sum it was quoted on is kept, or the interest could not be stated against anything.');
        Assert.areEqual(12, request.EMI_Months__c);
        Assert.areEqual(14.00, request.EMI_Interest_Rate__c);
        Assert.areEqual(17957.42, request.EMI_Monthly_Amount__c);
        Assert.areEqual(215489.08, request.EMI_Total_Payable__c);
        Assert.isFalse(request.EMI_No_Cost__c);

        Assert.isNotNull(out.token, 'Still an ordinary link: same token, same URL, same everything else.');
        Assert.isNotNull(out.url);
        Assert.areEqual(215489.08, out.amount, 'What the caller is told was raised is what will be collected.');
    }

    @IsTest
    static void generateEmiLinkRecordsANoCostPlanAsOne() {
        merchantWithGateway();

        Test.startTest();
        PayForceLinkService.GeneratedLink out = PayForceLinkService.generateEmiLink(
            null, 1200, 'USD', 7, new List<String>(), null, 'Guest', 6, null, true
        );
        Test.stopTest();

        Payment_Request__c request = [
            SELECT Amount__c, EMI_Principal_Amount__c, EMI_Interest_Rate__c, EMI_Total_Payable__c,
                   EMI_No_Cost__c, EMI_Monthly_Amount__c
            FROM Payment_Request__c WHERE Id = :out.paymentRequestId
        ];
        Assert.isTrue(request.EMI_No_Cost__c);
        Assert.areEqual(0, request.EMI_Interest_Rate__c);
        Assert.areEqual(1200.00, request.Amount__c, 'No interest, so the total collected is the principal.');
        Assert.areEqual(request.Amount__c, request.EMI_Principal_Amount__c,
            'The two are the same number for a No-Cost plan, which is what No-Cost means.');
        Assert.areEqual(request.Amount__c, request.EMI_Total_Payable__c);
        Assert.areEqual(200.00, request.EMI_Monthly_Amount__c);
    }

    /** The audience is decided exactly as it is for any other link - nothing about EMI changes it. */
    @IsTest
    static void generateEmiLinkHonoursTheCommunityAudience() {
        Merchant__c m = merchantWithGateway();
        Account payer = PayForceTestDataFactory.payerAccount('emi.payer@example.com');

        Test.startTest();
        PayForceLinkService.GeneratedLink out = PayForceLinkService.generateEmiLink(
            null, 5000, 'USD', 7, new List<String>{ 'emi.payer@example.com' }, null, 'Community', 6, 12, false
        );
        Test.stopTest();

        Payment_Link__c link = [
            SELECT Recipient_User_Type__c, Payer_Account__c FROM Payment_Link__c WHERE Id = :out.paymentLinkId
        ];
        Assert.areEqual('Community', link.Recipient_User_Type__c, 'Login is required for this audience.');
        Assert.areEqual(payer.Id, link.Payer_Account__c, 'And the sharing set needs the account to match on.');
    }

    @IsTest
    static void generateEmiLinkForAGuestRequiresNoAccountAndNoLogin() {
        merchantWithGateway();

        Test.startTest();
        PayForceLinkService.GeneratedLink out = PayForceLinkService.generateEmiLink(
            null, 5000, 'USD', 7, new List<String>{ 'stranger@example.com' }, null, 'Guest', 6, 12, false
        );
        Test.stopTest();

        Payment_Link__c link = [
            SELECT Recipient_User_Type__c, Payer_Account__c FROM Payment_Link__c WHERE Id = :out.paymentLinkId
        ];
        Assert.areEqual('Guest', link.Recipient_User_Type__c, 'No login gate for this audience.');
        Assert.isNull(link.Payer_Account__c, 'Nobody signs in, so there is no account for a sharing set to match.');
    }

    /**
     * Refused before anything is written. The quote runs first for exactly this reason - a plan
     * that cannot be quoted must not leave a Payment_Request__c behind with no plan on it.
     */
    @IsTest
    static void generateEmiLinkRefusesAnUnquotablePlanAndWritesNothing() {
        merchantWithGateway();

        Test.startTest();
        try {
            PayForceLinkService.generateEmiLink(
                null, 1000, 'USD', 7, new List<String>(), null, 'Guest', 7, 12, false
            );
            Assert.fail('Seven months is not a tenure on offer.');
        } catch (AuraHandledException e) {
            Assert.isTrue(e.getMessage().contains('how many months'), e.getMessage());
        }
        Test.stopTest();

        Assert.areEqual(0, [SELECT COUNT() FROM Payment_Request__c], 'Nothing was written for a plan that was refused.');
        Assert.areEqual(0, [SELECT COUNT() FROM Payment_Link__c]);
    }

    /** The existing entry point must not have grown a plan. Its requests carry none, as before. */
    @IsTest
    static void anOrdinaryGeneratedLinkCarriesNoPlanAtAll() {
        merchantWithGateway();

        Test.startTest();
        PayForceLinkService.GeneratedLink out = PayForceLinkService.generateLink(
            null, 500, 'USD', 7, new List<String>(), null, 'Guest'
        );
        Test.stopTest();

        Payment_Request__c request = [
            SELECT Amount__c, Payment_Type__c, EMI_Months__c, EMI_Principal_Amount__c,
                   EMI_Total_Payable__c, EMI_No_Cost__c
            FROM Payment_Request__c WHERE Id = :out.paymentRequestId
        ];
        Assert.areEqual('Generate Link', request.Payment_Type__c);
        Assert.areEqual(500.00, request.Amount__c, 'An ordinary link still collects exactly what was asked for.');
        Assert.isNull(request.EMI_Principal_Amount__c);
        Assert.isNull(request.EMI_Months__c, 'Null months is how the checkout knows to show no breakdown.');
        Assert.isNull(request.EMI_Total_Payable__c);
        Assert.isFalse(request.EMI_No_Cost__c);
    }

    /**
     * The whole reason for the EMI carve-out in raiseLink: a payer settling instalment 6 in month
     * 6 needs the same link that worked for instalment 1, whatever a caller passes in.
     */
    @IsTest
    static void generateEmiLinkNeverExpiresRegardlessOfWhatIsPassed() {
        merchantWithGateway();

        Test.startTest();
        PayForceLinkService.GeneratedLink out = PayForceLinkService.generateEmiLink(
            null, 1200, 'USD', 7, new List<String>(), null, 'Guest', 6, 12, false
        );
        Test.stopTest();

        Assert.isNull(out.expiresOn, 'An EMI link must not expire, even though 7 valid days was passed in.');
        Payment_Link__c link = [SELECT Expiry_Date__c FROM Payment_Link__c WHERE Id = :out.paymentLinkId];
        Assert.isNull(link.Expiry_Date__c, 'And the stored record carries no expiry either.');
    }

    /** Same guarantee, this time against the Config Hub's own mapped window rather than a caller-supplied one. */
    @IsTest
    static void generateEmiLinkNeverExpiresUnderAMappedWindow() {
        merchantWithGateway();
        PayForceObjectMappingService.saveMappingWithLinkValidity(null, 'Account', 'AnnualRevenue', null, true, 7);
        Account a = new Account(Name = 'EMI Window Co', AnnualRevenue = 5000);
        insert a;

        Test.startTest();
        // Null validity is what the record page sends when nobody picked a window themselves -
        // exactly what would fall back to the Account's 7-day mapping for an ordinary link.
        PayForceLinkService.GeneratedLink out = PayForceLinkService.generateEmiLink(
            a.Id, 1200, 'USD', null, new List<String>(), null, 'Guest', 6, 12, false
        );
        Test.stopTest();

        Assert.isNull(out.expiresOn, 'The Account object is mapped to a 7-day window, but an EMI plan must ignore it.');
    }

    // ------------------------------------------------------------------ mapped link expiration

    /** The days between now and a link's expiry, rounded, so a test is not tied to the second it ran in. */
    private static Long daysUntil(Datetime expiresOn) {
        return Math.round((expiresOn.getTime() - System.now().getTime()) / 86400000.0);
    }

    @IsTest
    static void contextReportsTheMappedLinkWindow() {
        merchantWithGateway();
        PayForceObjectMappingService.saveMappingWithLinkValidity(null, 'Account', 'AnnualRevenue', null, true, 30);
        Account a = new Account(Name = 'Window Context Co');
        insert a;

        Test.startTest();
        PayForceLinkService.LinkContext ctx = PayForceLinkService.getLinkContext(a.Id);
        Test.stopTest();

        Assert.areEqual(30, ctx.defaultValidDays, 'The record page is told the window its object is mapped to.');
    }

    @IsTest
    static void contextFallsBackToAWeekWithoutAMapping() {
        merchantWithGateway();
        Account a = new Account(Name = 'Window No Mapping Co');
        insert a;

        Test.startTest();
        PayForceLinkService.LinkContext withRecord = PayForceLinkService.getLinkContext(a.Id);
        PayForceLinkService.LinkContext withoutRecord = PayForceLinkService.getLinkContext(null);
        Test.stopTest();

        Assert.areEqual(7, withRecord.defaultValidDays, 'No mapping means the default week.');
        Assert.areEqual(7, withoutRecord.defaultValidDays, 'No record means the default week.');
    }

    @IsTest
    static void aLinkFollowsItsObjectsMappedWindow() {
        merchantWithGateway();
        PayForceObjectMappingService.saveMappingWithLinkValidity(null, 'Account', 'AnnualRevenue', null, true, 60);
        Account a = new Account(Name = 'Mapped Window Co', AnnualRevenue = 100);
        insert a;

        Test.startTest();
        // Null validity is what the record page sends when nobody picked a window themselves.
        PayForceLinkService.GeneratedLink g = PayForceLinkService.generateLink(a.Id, 10, 'USD', null, null, null, null);
        Test.stopTest();

        Assert.areEqual(60, daysUntil(g.expiresOn), 'The link lives as long as the Account mapping says.');
        Payment_Link__c link = [SELECT Expiry_Date__c FROM Payment_Link__c WHERE Id = :g.paymentLinkId];
        Assert.areEqual(60, daysUntil(link.Expiry_Date__c), 'And so does the stored record, not just the reply.');
    }

    @IsTest
    static void differentObjectsRaiseLinksWithDifferentWindows() {
        merchantWithGateway();
        PayForceObjectMappingService.saveMappingWithLinkValidity(null, 'Account', 'AnnualRevenue', null, true, 3);
        PayForceObjectMappingService.saveMappingWithLinkValidity(null, 'Opportunity', 'Amount', null, true, 90);
        Account a = new Account(Name = 'Short Window Co', AnnualRevenue = 100);
        insert a;
        Opportunity o = new Opportunity(
            Name = 'Long Window Deal', StageName = 'Prospecting', CloseDate = Date.today().addDays(30), Amount = 100
        );
        insert o;

        Test.startTest();
        PayForceLinkService.GeneratedLink fromAccount = PayForceLinkService.generateLink(a.Id, 10, 'USD', null, null, null, null);
        PayForceLinkService.GeneratedLink fromOpp = PayForceLinkService.generateLink(o.Id, 10, 'USD', null, null, null, null);
        Test.stopTest();

        Assert.areEqual(3, daysUntil(fromAccount.expiresOn), 'Account is mapped to three days.');
        Assert.areEqual(90, daysUntil(fromOpp.expiresOn), 'Opportunity is mapped to ninety.');
    }

    @IsTest
    static void aRecordWithNoMappingGetsTheDefaultWeek() {
        merchantWithGateway();
        Account a = new Account(Name = 'Unmapped Window Co');
        insert a;

        Test.startTest();
        PayForceLinkService.GeneratedLink g = PayForceLinkService.generateLink(a.Id, 10, 'USD', null, null, null, null);
        Test.stopTest();

        Assert.areEqual(7, daysUntil(g.expiresOn), 'Nothing configured means seven days.');
    }

    @IsTest
    static void aMappingWithNoStoredWindowGetsTheDefaultWeek() {
        merchantWithGateway();
        PayForceObjectMappingService.SaveResult r =
            PayForceObjectMappingService.saveMappingWithLinkValidity(null, 'Account', 'AnnualRevenue', null, true, 90);
        update new Payment_Object_Mapping__c(Id = r.developerName, Link_Validity_Days__c = null);
        Account a = new Account(Name = 'Blank Window Co', AnnualRevenue = 100);
        insert a;

        Test.startTest();
        PayForceLinkService.GeneratedLink g = PayForceLinkService.generateLink(a.Id, 10, 'USD', null, null, null, null);
        Test.stopTest();

        Assert.areEqual(7, daysUntil(g.expiresOn), 'A mapping saved before the field existed still gets a week.');
    }

    @IsTest
    static void aWindowPickedOnTheCardStillBeatsTheMapping() {
        merchantWithGateway();
        PayForceObjectMappingService.saveMappingWithLinkValidity(null, 'Account', 'AnnualRevenue', null, true, 60);
        Account a = new Account(Name = 'Explicit Window Co', AnnualRevenue = 100);
        insert a;

        Test.startTest();
        PayForceLinkService.GeneratedLink chosen = PayForceLinkService.generateLink(a.Id, 10, 'USD', 1, null, null, null);
        PayForceLinkService.GeneratedLink noLimit = PayForceLinkService.generateLink(a.Id, 10, 'USD', 0, null, null, null);
        Test.stopTest();

        Assert.areEqual(1, daysUntil(chosen.expiresOn), 'A deliberate choice is honoured.');
        Assert.isNull(noLimit.expiresOn, 'And so is a deliberate No limit.');
    }

    @IsTest
    static void aDisabledMappingNoLongerSetsTheWindow() {
        merchantWithGateway();
        PayForceObjectMappingService.SaveResult r =
            PayForceObjectMappingService.saveMappingWithLinkValidity(null, 'Account', 'AnnualRevenue', null, true, 60);
        PayForceObjectMappingService.disableMapping(r.developerName);
        Account a = new Account(Name = 'Disabled Window Co', AnnualRevenue = 100);
        insert a;

        Test.startTest();
        PayForceLinkService.GeneratedLink g = PayForceLinkService.generateLink(a.Id, 10, 'USD', null, null, null, null);
        Test.stopTest();

        Assert.areEqual(7, daysUntil(g.expiresOn), 'A switched-off mapping is treated as no mapping.');
    }

    @IsTest
    static void aScheduledLinkFollowsTheMappedWindowToo() {
        Merchant__c m = merchantWithGateway();
        PayForceObjectMappingService.saveMappingWithLinkValidity(null, 'Account', 'AnnualRevenue', null, true, 30);
        Account a = new Account(Name = 'Scheduled Window Co', AnnualRevenue = 100);
        insert a;
        Payment_Request__c request = new Payment_Request__c(
            Merchant__c = m.Id, Amount__c = 10, Status__c = 'Scheduled', Delivery_Channel__c = 'Email',
            Related_Record_Id__c = String.valueOf(a.Id), Scheduled_Date_Time__c = System.now().addDays(1)
        );
        insert request;

        Test.startTest();
        PayForceLinkService.GeneratedLink g = PayForceLinkService.fulfillScheduledRequest(request.Id);
        Test.stopTest();

        Assert.areEqual(30, daysUntil(g.expiresOn), 'A link minted by the scheduler uses the same window.');
    }
}
