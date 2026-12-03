/**
 * PayForceTestDataFactory
 * -----------------------
 * Single source of test data for every GatewayForce test class. Each method inserts
 * exactly one record and returns it with its Id populated.
 *
 * Field API names used here were read from the deployed object metadata under
 * force-app/main/default/objects/ - nothing is guessed.
 *
 * SECURITY: no method here fabricates a card number, a CVV or a gateway secret.
 * Payment method values are opaque test tokens only.
 */
@isTest
public class PayForceTestDataFactory {
    /**
     * Raised when a test hands a fixture a picklist value that is not deployed on the field.
     * A named exception rather than a bare one so the failure line in the test log says what
     * went wrong before you open the class.
     */
    public class PayForceTestDataException extends Exception {
    }

    /** Milliseconds stamp, computed once per transaction, keeps unique/external-id fields collision free. */
    private static final String RUN_STAMP = String.valueOf(DateTime.now().getTime()).right(10);

    /** Per-transaction counter so several records of the same type stay distinguishable. */
    private static Integer counter = 0;

    private static String nextSuffix() {
        counter++;
        String seq = String.valueOf(counter);
        while (seq.length() < 3) {
            seq = '0' + seq;
        }
        return seq;
    }

    /**
     * Inserts and returns a fully populated Merchant__c.
     * Pricing_Tier__c and Subscription_Status__c are required picklists on the object,
     * so both are set explicitly rather than relying on the declared default.
     */
    public static Merchant__c merchant() {
        String suffix = nextSuffix();
        Merchant__c m = new Merchant__c(
            Name = 'GatewayForce Test Merchant ' + suffix,
            Legal_Name__c = 'GatewayForce Test Merchant ' + suffix + ' Pty Ltd',
            Org_ID__c = 'PF' + RUN_STAMP + suffix,
            Primary_Contact_Email__c = 'merchant' + suffix + '@gatewayforce.test.invalid',
            Billing_Address__c = '1 Test Street\nSydney NSW 2000\nAustralia',
            Default_Currency__c = 'USD',
            Pricing_Tier__c = 'Growth',
            Subscription_Status__c = 'Active',
            KYC_Verified__c = true,
            KYC_Verified_Date__c = Date.today().addDays(-30)
        );
        insert m;
        return m;
    }

    /**
     * Inserts and returns a Gateway_Connection__c for the supplied merchant.
     * Connection_Status__c is Tested, so the record is legally activatable under the
     * GatewayConnectionTriggerHandler rule that a connection may only go active from status
     * Tested or Active.
     *
     * Is_Default__c mirrors Is_Active__c, matching the handler rule that default follows active.
     * No secret ever lands on this record - the Named Credential holds the credential.
     *
     * Gateway_Name__c is deliberately Other. PayForceGatewayService now routes anything named
     * Stripe to PayForceStripeAdapter, which speaks a different wire format, so a factory that
     * quietly said Stripe would drag every generic-dialect test onto the Stripe code path and
     * assert against the wrong parser. Tests that want Stripe ask for it by name.
     */
    public static Gateway_Connection__c gateway(Merchant__c m, Boolean active) {
        return gateway(m, active, 'Other');
    }

    /** As gateway(m, active), for a test that cares which processor the connection names. */
    public static Gateway_Connection__c gateway(Merchant__c m, Boolean active, String gatewayName) {
        Boolean isActive = (active == true);
        Gateway_Connection__c g = new Gateway_Connection__c(
            Name = gatewayName + ' Sandbox ' + nextSuffix(),
            Merchant__c = m.Id,
            Gateway_Name__c = gatewayName,
            Environment__c = 'Sandbox',
            // Several tests pin this exact string, so it stays put. It is an identifier only.
            Named_Credential_API_Name__c = 'PayForce_Stripe_Sandbox',
            Connection_Status__c = 'Tested',
            Is_Active__c = isActive,
            Is_Default__c = isActive,
            Routing_Priority__c = 1,
            Last_Test_Date__c = System.now()
        );
        insert g;
        return g;
    }

    /**
     * Inserts and returns an active Site_Configuration__c carrying the four Inverted colours.
     *   Background_Color__c #F7F8F0  page ground and the ink on the card
     *   Primary_Color__c    #355872  card surface and the button label
     *   Accent_Color__c     #9CD5FF  button fill, hairlines, sheen
     *   Muted_Color__c      #7AAACE  orbit body and muted labels - decorative only, never text
     */
    public static Site_Configuration__c siteConfig(Merchant__c m) {
        String suffix = nextSuffix();
        Site_Configuration__c sc = new Site_Configuration__c(
            Name = 'Inverted Checkout ' + suffix,
            Merchant__c = m.Id,
            Site_Name__c = 'GatewayForce Checkout',
            Experience_Site_Name__c = 'GatewayForce Checkout',
            Theme__c = 'Custom',
            Font_Family__c = 'Inter',
            Font_Size__c = 'Medium',
            Background_Color__c = '#F7F8F0',
            Primary_Color__c = '#355872',
            Accent_Color__c = '#9CD5FF',
            Muted_Color__c = '#7AAACE',
            Checkout_Layout__c = 'Single Card',
            Guest_Access_Enabled__c = true,
            Community_Access_Enabled__c = true,
            Is_Active__c = true
        );
        insert sc;
        return sc;
    }

    /**
     * Inserts and returns a Payment_Request__c for the supplied merchant and amount.
     * Status__c starts at Sent so that a checkout flow moving it to Paid is a real transition.
     */
    /**
     * An Account with a Contact on it at the supplied address - what a Community recipient has to
     * be before PayForceLinkService can find an account to stamp on Payer_Account__c, which is what
     * the Customer Community sharing set matches to let that payer open their own link.
     *
     * WHY THE CONTACT IS ASSEMBLED THROUGH THE DESCRIBE
     *   A literal `new Contact(LastName = ..., Email = ...)` fails in this org with
     *   REQUIRED_FIELD_MISSING: Contact carries a required custom field that this repo does not
     *   define, so it exists here and in no scratch org built from this source. Naming that field
     *   in code would swap one broken direction for the other. Filling whatever required custom
     *   fields the running org actually has works in both.
     *
     * @return the Account, so a test can assert Payer_Account__c against its Id.
     */
    public static Account payerAccount(String email) {
        Account account = new Account(Name = 'Payer ' + email);
        insert account;

        Contact payer = new Contact(LastName = 'Payer', AccountId = account.Id, Email = email);
        for (Schema.SObjectField field : Schema.SObjectType.Contact.fields.getMap().values()) {
            Schema.DescribeFieldResult described = field.getDescribe();
            if (!described.isCustom() || described.isNillable() || !described.isCreateable()) {
                continue;
            }
            Object placeholder = placeholderFor(described);
            if (placeholder != null) {
                payer.put(field, placeholder);
            }
        }
        insert payer;
        return account;
    }

    /** Something harmless of the right type, or null when nothing can be fabricated for it. */
    private static Object placeholderFor(Schema.DescribeFieldResult described) {
        switch on described.getType() {
            when CURRENCY, DOUBLE, INTEGER, LONG, PERCENT {
                return 0;
            }
            when DATE {
                return Date.today();
            }
            when DATETIME {
                return System.now();
            }
            when BOOLEAN {
                return false;
            }
            when PICKLIST {
                List<Schema.PicklistEntry> entries = described.getPicklistValues();
                return entries.isEmpty() ? null : (Object) entries[0].getValue();
            }
            when STRING, TEXTAREA, EMAIL, PHONE, URL {
                return 'x';
            }
            when else {
                return null;
            }
        }
    }

    public static Payment_Request__c request(Merchant__c m, Decimal amount) {
        Payment_Request__c pr = new Payment_Request__c(
            Merchant__c = m.Id,
            Amount__c = amount,
            Status__c = 'Sent',
            Delivery_Channel__c = 'Email',
            Due_Date__c = Date.today().addDays(14),
            Sent_Date__c = System.now(),
            Message__c = 'Test payment request raised by PayForceTestDataFactory.'
        );
        insert pr;
        return pr;
    }

    /**
     * Inserts and returns an Active Payment_Link__c for the supplied request, carrying the
     * supplied opaque token verbatim. Expires in 30 days, one allowed use, zero uses so far,
     * so the record passes every checkout validation out of the box.
     *
     * The merchant is copied straight off the in-memory request, so no SOQL query is needed.
     */
    public static Payment_Link__c link(Payment_Request__c pr, String token) {
        // Read the lookup directly rather than through getPopulatedFieldsAsMap(). This org carries the
        // GatewayForce namespace, so that map is keyed GatewayForce__Merchant__c and a containsKey on the
        // bare name silently misses, leaving the link with no merchant â€” which then strands the gateway
        // lookup and the theme lookup downstream. Direct field access resolves the namespace for us.
        Id merchantId = pr.Merchant__c;

        Payment_Link__c pl = new Payment_Link__c(
            Payment_Request__c = pr.Id,
            Merchant__c = merchantId,
            Link_Token__c = token,
            Status__c = 'Active',
            Expiry_Date__c = System.now().addDays(30),
            Max_Allowed_Uses__c = 1,
            Use_Count__c = 0,
            Delivery_Channel__c = 'Email',
            Recipient_User_Type__c = 'Guest'
        );
        insert pl;
        return pl;
    }

    // ================================================================================
    // TRANSACTION, REFUND, SETTLEMENT, METHOD AND WEBHOOK FIXTURES
    // --------------------------------------------------------------------------------
    // Every picklist value below was read out of the deployed field file named beside it.
    // All five picklists are <restricted>true</restricted>, so an unlisted value is rejected
    // by the platform at DML time with an unhelpful INVALID_OR_NULL_FOR_RESTRICTED_PICKLIST.
    // The factory checks the argument up front instead, and names the legal values in the
    // message, so a typo in a test surfaces where it was typed.
    //
    // MASTER-DETAIL WARNING. Refund__c.Payment__c, Settlement_Batch__c.Merchant__c,
    // Payment_Method__c.Merchant__c and Chargeback__c.Payment__c are Master-Detail, not Lookup.
    // The parent is mandatory and every one of these methods will fail without an inserted
    // parent record - pass a record that came back from merchant() or payment(), never a
    // hand-built in-memory sObject.
    //
    // Payment__c.Total_Refunded__c is a roll-up summary of Refund__c.Refund_Amount__c filtered
    // to Status__c = 'Processed'. It recalculates on insert, so a test that wants a payment with
    // a non-zero refunded balance builds it with refund(p, amount, 'Processed') and then re-queries
    // the payment - the in-memory copy returned by payment() will not carry the new roll-up.
    // ================================================================================

    /** Deployed Payment__c.Status__c values. Read-only - never mutate this set from a test. */
    public static final Set<String> PAYMENT_STATUSES = new Set<String>{
        'Pending',
        'Authorized',
        'Captured',
        'Failed',
        'Refunded',
        'Partially Refunded',
        'Disputed',
        'Voided'
    };

    /** Deployed Refund__c.Status__c values. Read-only. */
    public static final Set<String> REFUND_STATUSES = new Set<String>{
        'Submitted',
        'Approved',
        'Denied',
        'Processed'
    };

    /** Deployed Settlement_Batch__c.Reconciliation_Status__c values. Read-only. */
    public static final Set<String> RECONCILIATION_STATUSES = new Set<String>{
        'Pending',
        'Reconciled',
        'Mismatch'
    };

    /** Deployed Webhook_Event__c.Processing_Status__c values. Read-only. */
    public static final Set<String> WEBHOOK_PROCESSING_STATUSES = new Set<String>{
        'Received',
        'Processed',
        'Failed',
        'Duplicate'
    };

    /** Deployed Webhook_Event__c.Event_Type__c values. Read-only. */
    public static final Set<String> WEBHOOK_EVENT_TYPES = new Set<String>{
        'payment.authorized',
        'payment.captured',
        'payment.failed',
        'refund.processed',
        'chargeback.created',
        'payout.settled',
        'Other'
    };

    /**
     * Deployed Payment_Method__c.Method_Type__c values. Identical to the
     * Payment__c.Payment_Method_Type__c value set, but they are two separate deployed
     * picklists - do not assume one stays in step with the other. Read-only.
     */
    public static final Set<String> METHOD_TYPES = new Set<String>{
        'Cards',
        'ACH',
        'Apple Pay',
        'Google Pay',
        'PayPal',
        'PayPal Wallet',
        'Pay in 4',
        'Venmo',
        'Wallets',
        'Regional Direct Debits',
        'Local Bank Transfers',
        'Square Pay',
        'Gift Cards',
        'UPI',
        'Net Banking',
        'Pay Later',
        // Retired from every gateway catalogue but still deployed, because live rows carry them.
        'Credit Card',
        'Debit Card',
        'Wallet',
        'Bank Transfer'
    };

    /** Deployed Refund__c.Reason_Code__c values. Read-only. */
    public static final Set<String> REFUND_REASON_CODES = new Set<String>{
        'Customer Request',
        'Duplicate Charge',
        'Fraud',
        'Product Not Received',
        'Product Unacceptable',
        'Service Cancelled',
        'Other'
    };

    /** Deployed Chargeback__c.Outcome__c values. Read-only. */
    public static final Set<String> CHARGEBACK_OUTCOMES = new Set<String>{ 'Pending', 'Won', 'Lost', 'Reversed' };

    /** Payment statuses that imply the gateway has already settled or reversed the money. */
    private static final Set<String> SETTLED_PAYMENT_STATUSES = new Set<String>{
        'Captured',
        'Refunded',
        'Partially Refunded'
    };

    /**
     * Inserts and returns a Payment__c for the supplied merchant and gateway connection.
     *
     * status must be one of PAYMENT_STATUSES (objects/Payment__c/fields/Status__c.field-meta.xml):
     * Pending, Authorized, Captured, Failed, Refunded, Partially Refunded, Disputed, Voided.
     * Status__c is required as well as restricted, so a blank argument becomes Pending - the
     * declared default - rather than failing the insert. Matching is case-insensitive and the
     * canonical casing is stored, so 'captured' is accepted and written as 'Captured'.
     *
     * A null amount becomes 100.00 because Amount__c is required.
     * Capture_Type__c is required too and is set to Auto explicitly rather than relying on its
     * declared default.
     *
     * Processed_Date__c is stamped only for the statuses where money has actually moved
     * (Captured, Refunded, Partially Refunded), so a test of a capture or a refund can assert
     * that the field went from null to populated.
     *
     * SECURITY: Gateway_Transaction_Token__c carries an opaque test token, never a card number.
     * The 'tok_' prefix and the run stamp keep it unique per transaction and obviously fake.
     */
    public static Payment__c payment(Merchant__c m, Gateway_Connection__c gc, Decimal amount, String status) {
        String resolvedStatus = canonicalValue('Payment__c.Status__c', status, 'Pending', PAYMENT_STATUSES);

        Payment__c p = new Payment__c(
            // Direct field assignment on the in-memory parents. Reading pr.Merchant__c style
            // lookups straight off the record avoids getPopulatedFieldsAsMap(), whose keys carry
            // the GatewayForce prefix in this org.
            Merchant__c = (m == null) ? null : m.Id,
            Gateway_Connection__c = (gc == null) ? null : gc.Id,
            Amount__c = (amount == null) ? 100.00 : amount,
            Currency__c = 'USD',
            Status__c = resolvedStatus,
            Capture_Type__c = 'Auto',
            Payment_Method_Type__c = 'Credit Card',
            Initiation_Channel__c = 'Portal Checkout',
            Gateway_Transaction_Token__c = 'tok_' + RUN_STAMP + nextSuffix()
        );

        if (SETTLED_PAYMENT_STATUSES.contains(resolvedStatus)) {
            p.Processed_Date__c = System.now();
        }
        if (resolvedStatus == 'Failed') {
            p.Gateway_Response_Code__c = 'declined';
            p.Gateway_Error_Message__c = 'Simulated decline raised by PayForceTestDataFactory.';
        }

        insert p;
        return p;
    }

    /**
     * Inserts and returns a Captured Payment__c - the state every refund, settlement and
     * capture-side test starts from. Processed_Date__c is stamped, so the payment looks like one
     * the gateway has already settled.
     */
    public static Payment__c capturedPayment(Merchant__c m, Gateway_Connection__c gc, Decimal amount) {
        return payment(m, gc, amount, 'Captured');
    }

    /**
     * Inserts and returns a Refund__c against the supplied payment.
     *
     * status must be one of REFUND_STATUSES (objects/Refund__c/fields/Status__c.field-meta.xml):
     * Submitted, Approved, Denied, Processed. Blank becomes Submitted, the declared default.
     *
     * Payment__c is Master-Detail and required: p must be an inserted record.
     * Refund_Amount__c is required; a null amount becomes 25.00.
     * Reason_Code__c is set to Customer Request, a value confirmed present in the deployed
     * picklist, so the row is realistic without the caller having to supply one.
     *
     * Processed_Date__c is stamped only for Processed. Gateway_Refund_Id__c is deliberately left
     * null even then, so a test of PayForceRefundController.processRefund can assert that the
     * method is what populates it.
     *
     * A Processed refund feeds the Payment__c.Total_Refunded__c roll-up. Re-query the payment to
     * see the new value - the caller's in-memory copy is stale the moment this returns.
     */
    public static Refund__c refund(Payment__c p, Decimal amount, String status) {
        String resolvedStatus = canonicalValue('Refund__c.Status__c', status, 'Submitted', REFUND_STATUSES);

        Refund__c r = new Refund__c(
            Payment__c = (p == null) ? null : p.Id,
            Refund_Amount__c = (amount == null) ? 25.00 : amount,
            Status__c = resolvedStatus,
            Reason_Code__c = 'Customer Request'
        );

        if (resolvedStatus == 'Processed') {
            r.Processed_Date__c = System.now();
        }

        insert r;
        return r;
    }

    /**
     * Inserts and returns a Settlement_Batch__c for the merchant and date supplied.
     *
     * Merchant__c is Master-Detail and required: m must be an inserted record.
     * Batch_Date__c is required; a null batchDate becomes today.
     * Reconciliation_Status__c is required and restricted, and is always left at Pending, the
     * declared default - moving it to Reconciled or Mismatch is the job of
     * PayForceSettlementService.reconcile, and a fixture that pre-decided the answer would make
     * that test prove nothing.
     *
     * Expected_Amount__c and Deposited_Amount__c are written exactly as supplied, including null,
     * so a test can build the unposted-deposit case. Variance__c is a formula
     * (Deposited_Amount__c - Expected_Amount__c) and is not settable here.
     *
     * Gateway__c is set to Stripe, confirmed present in the deployed picklist and matching the
     * gateway() fixture.
     */
    public static Settlement_Batch__c settlementBatch(Merchant__c m, Date batchDate, Decimal expected, Decimal deposited) {
        Settlement_Batch__c sb = new Settlement_Batch__c(
            Merchant__c = (m == null) ? null : m.Id,
            Batch_Date__c = (batchDate == null) ? Date.today() : batchDate,
            Expected_Amount__c = expected,
            Deposited_Amount__c = deposited,
            Gateway__c = 'Stripe',
            Reconciliation_Status__c = 'Pending'
        );
        insert sb;
        return sb;
    }

    /**
     * Inserts and returns a Payment_Method__c for the merchant supplied.
     *
     * methodType must be one of METHOD_TYPES
     * (objects/Payment_Method__c/fields/Method_Type__c.field-meta.xml): Credit Card, Debit Card,
     * ACH, Apple Pay, Google Pay, PayPal, Bank Transfer. Blank becomes Credit Card, the declared
     * default. Method_Type__c is required as well as restricted.
     *
     * Merchant__c is Master-Detail and required: m must be an inserted record.
     * This object's Name is a Text name field, not an AutoNumber, so a name is set explicitly -
     * leaving it blank is a REQUIRED_FIELD_MISSING on insert. The suffix keeps several methods on
     * one merchant distinguishable.
     *
     * A null enabled argument is treated as false. Passing it explicitly matters: Is_Enabled__c
     * carries a defaultValue of true on the deployed field, so an unset checkbox is not the same
     * as a disabled one.
     */
    public static Payment_Method__c paymentMethod(Merchant__c m, String methodType, Boolean enabled) {
        String resolvedType = canonicalValue('Payment_Method__c.Method_Type__c', methodType, 'Credit Card', METHOD_TYPES);
        String suffix = nextSuffix();

        Payment_Method__c pm = new Payment_Method__c(
            Name = resolvedType + ' ' + suffix,
            Merchant__c = (m == null) ? null : m.Id,
            Method_Type__c = resolvedType,
            Display_Label__c = resolvedType,
            // Display_Order__c is Number(3,0); wrap the counter so a long-running test class that
            // builds more than 999 records cannot overflow the deployed precision.
            Display_Order__c = Math.mod(Integer.valueOf(suffix), 1000),
            Icon_Name__c = 'utility:payment',
            Is_Enabled__c = (enabled == true),
            Min_Amount__c = 1.00,
            Max_Amount__c = 100000.00
        );
        insert pm;
        return pm;
    }

    /**
     * Inserts and returns a Webhook_Event__c, optionally linked to a payment.
     *
     * Payment__c here is a Lookup, not Master-Detail, so a null payment is legal - an event that
     * arrived before its payment could be matched is a real case the webhook resource has to cope
     * with.
     *
     * External_Event_Id__c is required AND unique on the deployed field. A blank externalId
     * becomes a generated 'evt_' value carrying the run stamp, so two calls in one transaction
     * cannot collide on the unique index. Pass an explicit value when the test is about
     * de-duplication and needs two rows to share an id.
     *
     * eventType must be one of WEBHOOK_EVENT_TYPES
     * (objects/Webhook_Event__c/fields/Event_Type__c.field-meta.xml): payment.authorized,
     * payment.captured, payment.failed, refund.processed, chargeback.created, payout.settled,
     * Other. The field is optional but restricted, so blank becomes Other rather than null.
     *
     * Processing_Status__c is required and is left at Received, the declared default, because
     * advancing it to Processed, Failed or Duplicate is what PayForceWebhookResourceGuest is tested on.
     *
     * Raw_Payload__c is a small synthetic JSON body. It deliberately does NOT read any field off
     * the payment beyond its Id: a caller may hand in a record queried without
     * Gateway_Transaction_Token__c, and touching an unqueried field would throw SObjectException.
     * A test that needs a token in the payload should build that payload itself.
     *
     * SECURITY: no signing secret, no card data. Signature_Valid__c is set true to represent an
     * event that already passed HMAC validation.
     */
    public static Webhook_Event__c webhookEvent(Payment__c p, String externalId, String eventType) {
        String resolvedType = canonicalValue('Webhook_Event__c.Event_Type__c', eventType, 'Other', WEBHOOK_EVENT_TYPES);
        String resolvedId = String.isBlank(externalId) ? ('evt_' + RUN_STAMP + nextSuffix()) : externalId.trim();
        Id paymentId = (p == null) ? null : p.Id;

        JSONGenerator payload = JSON.createGenerator(false);
        payload.writeStartObject();
        payload.writeStringField('id', resolvedId);
        payload.writeStringField('type', resolvedType);
        payload.writeStringField('paymentId', (paymentId == null) ? '' : String.valueOf(paymentId));
        payload.writeEndObject();

        Webhook_Event__c we = new Webhook_Event__c(
            Payment__c = paymentId,
            External_Event_Id__c = resolvedId,
            Event_Type__c = resolvedType,
            Processing_Status__c = 'Received',
            Received_Date__c = System.now(),
            Signature_Valid__c = true,
            Raw_Payload__c = payload.getAsString()
        );
        insert we;
        return we;
    }

    /**
     * Inserts and returns a Chargeback__c against the supplied payment. Not in the minimum set,
     * but the dashboard's disputeCount and the webhook resource's chargeback.created branch both
     * need one, and a hand-rolled fixture in two places is exactly what this factory exists to
     * prevent.
     *
     * Payment__c is Master-Detail and required: p must be an inserted record.
     * outcome must be one of CHARGEBACK_OUTCOMES
     * (objects/Chargeback__c/fields/Outcome__c.field-meta.xml): Pending, Won, Lost, Reversed.
     * Blank becomes Pending, the declared default.
     *
     * Note that Chargeback__c carries no amount field of its own - the disputed amount lives on
     * the parent Payment__c.Amount__c.
     */
    public static Chargeback__c chargeback(Payment__c p, String outcome) {
        Chargeback__c cb = new Chargeback__c(
            Payment__c = (p == null) ? null : p.Id,
            Outcome__c = canonicalValue('Chargeback__c.Outcome__c', outcome, 'Pending', CHARGEBACK_OUTCOMES),
            Dispute_Reason__c = 'Cardholder does not recognise the transaction.',
            Filed_Date__c = Date.today()
        );
        insert cb;
        return cb;
    }

    /**
     * Resolves a supplied picklist argument to the exact value deployed on the field.
     *
     * Blank falls back to the field's declared default. Anything else is matched
     * case-insensitively against the deployed value set and returned in its canonical casing, so
     * 'partially refunded' is stored as 'Partially Refunded'.
     *
     * An unrecognised value throws here, naming the field and listing what is legal, rather than
     * travelling to the database and coming back as INVALID_OR_NULL_FOR_RESTRICTED_PICKLIST with
     * no clue which of the twelve fields on the row was at fault. Every one of these picklists is
     * declared restricted, so there is no scenario where an unlisted value would have worked.
     */
    private static String canonicalValue(String fieldApiName, String supplied, String fallback, Set<String> deployedValues) {
        if (String.isBlank(supplied)) {
            return fallback;
        }
        String trimmed = supplied.trim();
        for (String deployed : deployedValues) {
            if (deployed.equalsIgnoreCase(trimmed)) {
                return deployed;
            }
        }
        List<String> allowed = new List<String>(deployedValues);
        allowed.sort();
        throw new PayForceTestDataException(
            'PayForceTestDataFactory: "' +
                trimmed +
                '" is not a deployed value for ' +
                fieldApiName +
                '. Allowed values are: ' +
                String.join(allowed, ', ') +
                '.'
        );
    }
}