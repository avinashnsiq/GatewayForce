/**
 * PayForceAuthorizeNetWebhookVerifierTest
 * ---------------------------------------
 * Covers PayForceAuthorizeNetWebhookVerifier: a genuine delivery is trusted and re-described from
 * Authorize.Net's own answer, and everything else - a transaction Authorize.Net never issued, an event
 * that is not about a payment, a malformed body, an id that is not digits, an org with no connection,
 * an Authorize.Net that cannot be reached - is refused or dropped, with the right answer to give the
 * sender, and (where the test says so) without a single callout.
 *
 * The point of the file is the trust boundary: what the POSTED body claims must never reach what is
 * routed. Every callout goes through PayForceGatewayMock; nothing here reaches Authorize.Net.
 */
@isTest
private class PayForceAuthorizeNetWebhookVerifierTest {

    private static final String TRANSACTION_ID = '80060000777';

    private static final String KNOWN_TRANSACTION_BODY =
        '{"transaction":{"transId":"' + TRANSACTION_ID + '","transactionType":"authCaptureTransaction",' +
        '"transactionStatus":"capturedPendingSettlement","authAmount":5.00,"settleAmount":5.00,' +
        '"payment":{"bankAccount":{"accountType":"checking","routingNumber":"XXXX2882","accountNumber":"XXXX9012"}}},' +
        '"messages":{"resultCode":"Ok","message":[{"code":"I00001","text":"Successful."}]}}';

    private static final String UNKNOWN_TRANSACTION_BODY =
        '{"messages":{"resultCode":"Error","message":[{"code":"E00040","text":"The record cannot be found."}]}}';

    private static final String BAD_LOGIN_BODY =
        '{"messages":{"resultCode":"Error","message":[{"code":"E00007","text":"User authentication failed."}]}}';

    /** A delivery as Authorize.Net posts it. */
    private static String delivery(String eventType, String entityName, String id) {
        return '{"notificationId":"note-1234","eventType":"' + eventType + '","eventDate":"2026-09-24T09:40:00.000Z",' +
            '"webhookId":"wh-1","payload":{"responseCode":1,"authAmount":5.0,"entityName":"' + entityName + '","id":"' + id + '"}}';
    }

    private static String paymentEvent(String id) {
        return delivery('net.authorize.payment.authcapture.created', 'transaction', id);
    }

    private static Gateway_Connection__c authorizeNetConnection(Merchant__c merchant) {
        Gateway_Connection__c g = PayForceTestDataFactory.gateway(merchant, true, 'Authorize.Net');
        g.Authorize_Net_Api_Login_Id__c = 'testLoginId';
        g.Authorize_Net_Transaction_Key__c = 'testTransactionKey';
        update g;
        return g;
    }

    private static PayForceGatewayMock installMock(Integer status, String body) {
        PayForceGatewayMock mock = new PayForceGatewayMock(status, body);
        Test.setMock(HttpCalloutMock.class, mock);
        return mock;
    }

    private static PayForceWebhookVerification verify(String body) {
        return new PayForceAuthorizeNetWebhookVerifier().verify(null, null, body);
    }

    // ---------------------------------------------------------------- trusted

    @isTest
    static void aKnownTransactionIsTrustedAndRebuiltFromAuthorizeNetsOwnAnswer() {
        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Gateway_Connection__c connection = authorizeNetConnection(merchant);
        PayForceGatewayMock mock = installMock(200, KNOWN_TRANSACTION_BODY);

        Test.startTest();
        PayForceWebhookVerification verdict = verify(paymentEvent(TRANSACTION_ID));
        Test.stopTest();

        Assert.isTrue(verdict.trusted, 'A transaction Authorize.Net recognises is trusted.');
        Assert.areEqual(1, mock.callCount, 'One callout: the lookup.');
        Assert.isTrue(mock.lastRequest.getBody().contains('getTransactionDetailsRequest'), 'It asks for the details.');
        Assert.isTrue(mock.lastRequest.getBody().contains('"transId":"' + TRANSACTION_ID + '"'), 'It asks about this id.');
        Assert.isTrue(mock.lastRequest.getEndpoint().startsWith('callout:'), 'Through the Named Credential.');

        Map<String, Object> rebuilt = (Map<String, Object>) JSON.deserializeUntyped(verdict.body);
        Assert.areEqual('note-1234', rebuilt.get('notificationId'), 'The delivery id is the dedupe key.');
        Assert.areEqual('net.authorize.payment.authcapture.created', rebuilt.get('eventType'), 'The route selector is kept.');
        Assert.areEqual(String.valueOf(merchant.Id), rebuilt.get('merchantId'), 'The merchant is the connection that could see it.');
        Map<String, Object> txn = (Map<String, Object>) rebuilt.get('transaction');
        Assert.areEqual(TRANSACTION_ID, txn.get('transId'), 'The transaction id.');
        Assert.areEqual('capturedPendingSettlement', txn.get('transactionStatus'), 'The status is Authorize.Net\'s.');
        Assert.areEqual(true, txn.get('isBankAccount'), 'An eCheck is recognised by its bankAccount.');
        Assert.isFalse(verdict.body.contains('XXXX2882'), 'Nothing about the bank account is carried forward.');
        Assert.areEqual(connection.Id, [SELECT Id FROM Gateway_Connection__c WHERE Is_Active__c = TRUE LIMIT 1].Id, 'Sanity.');
    }

    @isTest
    static void whatThePostedBodyClaimsAboutTheStatusIsNeverRouted() {
        Merchant__c merchant = PayForceTestDataFactory.merchant();
        authorizeNetConnection(merchant);
        installMock(200, KNOWN_TRANSACTION_BODY);

        // A forgery naming a real id but claiming a different outcome.
        String forged = '{"notificationId":"note-9","eventType":"net.authorize.payment.void.created",' +
            '"payload":{"entityName":"transaction","id":"' + TRANSACTION_ID + '","transactionStatus":"voided","responseCode":3}}';

        Test.startTest();
        PayForceWebhookVerification verdict = verify(forged);
        Test.stopTest();

        Map<String, Object> rebuilt = (Map<String, Object>) JSON.deserializeUntyped(verdict.body);
        Map<String, Object> txn = (Map<String, Object>) rebuilt.get('transaction');
        Assert.areEqual('capturedPendingSettlement', txn.get('transactionStatus'),
            'Only the id is read from the body; the status is whatever Authorize.Net says it is.');
    }

    @isTest
    static void aDeliveryWithNoNotificationIdStillGetsADedupeKey() {
        authorizeNetConnection(PayForceTestDataFactory.merchant());
        installMock(200, KNOWN_TRANSACTION_BODY);
        String noId = '{"eventType":"net.authorize.payment.authcapture.created","payload":{"entityName":"transaction","id":"' +
            TRANSACTION_ID + '"}}';

        Test.startTest();
        PayForceWebhookVerification verdict = verify(noId);
        Test.stopTest();

        Map<String, Object> rebuilt = (Map<String, Object>) JSON.deserializeUntyped(verdict.body);
        Assert.areEqual('anet:' + TRANSACTION_ID + ':capturedPendingSettlement', rebuilt.get('notificationId'),
            'One key per transaction and status: exactly "have I acted on this".');
    }

    // ---------------------------------------------------------------- dropped quietly (2xx)

    @isTest
    static void aTransactionAuthorizeNetNeverIssuedIsDroppedQuietly() {
        authorizeNetConnection(PayForceTestDataFactory.merchant());
        installMock(200, UNKNOWN_TRANSACTION_BODY);

        Test.startTest();
        PayForceWebhookVerification verdict = verify(paymentEvent('99999999999'));
        Test.stopTest();

        Assert.isFalse(verdict.trusted, 'A forged id is not trusted.');
        Assert.isTrue(verdict.acknowledge, 'But it is answered 2xx: retrying will never make it real.');
    }

    @isTest
    static void anEventThatIsNotAboutAPaymentIsDroppedWithoutACallout() {
        authorizeNetConnection(PayForceTestDataFactory.merchant());
        PayForceGatewayMock mock = installMock(200, KNOWN_TRANSACTION_BODY);

        Test.startTest();
        PayForceWebhookVerification verdict = verify(delivery('net.authorize.customer.created', 'customerProfile', '123'));
        Test.stopTest();

        Assert.isFalse(verdict.trusted, 'Not ours to act on.');
        Assert.isTrue(verdict.acknowledge, 'Real, so answered 2xx.');
        Assert.areEqual(0, mock.callCount, 'No callout for something that was never going to be acted on.');
    }

    @isTest
    static void aPaymentEventAboutSomethingOtherThanATransactionIsDroppedWithoutACallout() {
        authorizeNetConnection(PayForceTestDataFactory.merchant());
        PayForceGatewayMock mock = installMock(200, KNOWN_TRANSACTION_BODY);

        Test.startTest();
        PayForceWebhookVerification verdict = verify(delivery('net.authorize.payment.authcapture.created', 'batch', '123'));
        Test.stopTest();

        Assert.isFalse(verdict.trusted, 'Only a transaction can be verified.');
        Assert.isTrue(verdict.acknowledge, 'Answered 2xx.');
        Assert.areEqual(0, mock.callCount, 'No callout.');
    }

    // ---------------------------------------------------------------- refused (4xx)

    @isTest
    static void aBodyThatIsNotJsonIsRefusedWithoutACallout() {
        authorizeNetConnection(PayForceTestDataFactory.merchant());
        PayForceGatewayMock mock = installMock(200, KNOWN_TRANSACTION_BODY);

        Test.startTest();
        PayForceWebhookVerification verdict = verify('this is not json');
        Test.stopTest();

        Assert.isFalse(verdict.trusted, 'Not a delivery.');
        Assert.isFalse(verdict.acknowledge, 'The sender is told so.');
        Assert.areEqual(0, mock.callCount, 'No callout.');
    }

    @isTest
    static void aTransactionIdThatIsNotDigitsIsRefusedBeforeItIsSentAnywhere() {
        authorizeNetConnection(PayForceTestDataFactory.merchant());
        PayForceGatewayMock mock = installMock(200, KNOWN_TRANSACTION_BODY);

        Test.startTest();
        PayForceWebhookVerification injected = verify(paymentEvent('1; DROP TABLE'));
        PayForceWebhookVerification blank = verify(paymentEvent(''));
        Test.stopTest();

        Assert.isFalse(injected.trusted, 'Not a transaction id.');
        Assert.isFalse(injected.acknowledge, 'Refused.');
        Assert.isFalse(blank.trusted, 'A missing id cannot be verified.');
        Assert.areEqual(0, mock.callCount, 'Nothing malformed is ever sent to Authorize.Net.');
    }

    @isTest
    static void anOrgWithNoAuthorizeNetConnectionRefusesRatherThanTrusts() {
        // A Stripe connection only: nothing to ask Authorize.Net with.
        PayForceTestDataFactory.gateway(PayForceTestDataFactory.merchant(), true, 'Stripe');
        PayForceGatewayMock mock = installMock(200, KNOWN_TRANSACTION_BODY);

        Test.startTest();
        PayForceWebhookVerification verdict = verify(paymentEvent(TRANSACTION_ID));
        Test.stopTest();

        Assert.isFalse(verdict.trusted, 'An unverifiable delivery and a verified one must never take the same path.');
        Assert.isFalse(verdict.acknowledge, 'Refused, so it is retried once a connection exists.');
        Assert.areEqual(0, mock.callCount, 'Nothing to call.');
    }

    @isTest
    static void aConnectionWithoutCredentialsIsNotAskedAndTheDeliveryIsRefused() {
        Gateway_Connection__c g = PayForceTestDataFactory.gateway(PayForceTestDataFactory.merchant(), true, 'Authorize.Net');
        PayForceGatewayMock mock = installMock(200, KNOWN_TRANSACTION_BODY);

        Test.startTest();
        PayForceWebhookVerification verdict = verify(paymentEvent(TRANSACTION_ID));
        Test.stopTest();

        Assert.isFalse(verdict.trusted, 'No saved credentials means no answer.');
        Assert.isFalse(verdict.acknowledge, 'Refused.');
        Assert.areEqual(0, mock.callCount, 'A connection with no credentials is never called with.');
        Assert.isNotNull(g.Id, 'Sanity.');
    }

    @isTest
    static void anAuthorizeNetThatCannotBeAskedIsRefusedSoItIsRetried() {
        authorizeNetConnection(PayForceTestDataFactory.merchant());
        installMock(500, '{}');

        Test.startTest();
        PayForceWebhookVerification verdict = verify(paymentEvent(TRANSACTION_ID));
        Test.stopTest();

        Assert.isFalse(verdict.trusted, 'No answer is not a yes.');
        Assert.isFalse(verdict.acknowledge, 'Not acknowledged: this is ours to fix, and the sender should try again.');
    }

    @isTest
    static void aRejectedLoginIsRefusedNotTreatedAsAnUnknownTransaction() {
        authorizeNetConnection(PayForceTestDataFactory.merchant());
        installMock(200, BAD_LOGIN_BODY);

        Test.startTest();
        PayForceWebhookVerification verdict = verify(paymentEvent(TRANSACTION_ID));
        Test.stopTest();

        Assert.isFalse(verdict.trusted, 'Bad credentials are not an answer.');
        Assert.isFalse(verdict.acknowledge,
            'E00007 must not be mistaken for "record not found" (which is answered 2xx): it is ours to fix.');
    }

    @isTest
    static void noMoreThanTheCapOfConnectionsIsEverAsked() {
        for (Integer i = 0; i < PayForceAuthorizeNetWebhookVerifier.MAX_CONNECTIONS + 3; i++) {
            Merchant__c merchant = PayForceTestDataFactory.merchant();
            authorizeNetConnection(merchant);
        }
        PayForceGatewayMock mock = installMock(200, UNKNOWN_TRANSACTION_BODY);

        Test.startTest();
        PayForceWebhookVerification verdict = verify(paymentEvent('99999999999'));
        Test.stopTest();

        Assert.isFalse(verdict.trusted, 'Nobody owns it.');
        Assert.isTrue(mock.callCount <= PayForceAuthorizeNetWebhookVerifier.MAX_CONNECTIONS,
            'One forged delivery can cost at most MAX_CONNECTIONS callouts.');
    }
}
