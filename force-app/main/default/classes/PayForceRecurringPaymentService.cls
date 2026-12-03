/**
 * PayForceRecurringPaymentService
 * --------------------------------
 * Sets up and cancels a Stripe subscription against a Payment_Request__c.
 *
 * WHY Payment_Request__c, Recurring_Payment__c AND Payment_Link__c ALL THREE
 *   Payment_Request__c is the same "an ask for money" record every other flow raises - it is what
 *   makes the setup show up on the Transactions tab alongside one-off links and cash. Recurring_Payment__c
 *   is the standing subscription behind it: it outlives the request, tracks Stripe's own subscription
 *   id, and is what future billing cycles (invoice.paid) update. Payment_Link__c is reused rather than
 *   invented a second time, exactly the way generateLink already pairs one with every Payment_Request__c -
 *   here it carries the Stripe Checkout Session URL the payer uses to authorise the subscription, so a
 *   record page that already knows how to show "the link raised for this request" needs no new branch
 *   for the recurring case.
 *
 * THIS CLASS NEVER CHARGES A CARD ITSELF
 *   startRecurringPayment only creates the standing records and asks Stripe to open a Checkout Session.
 *   Nothing is billed until the payer completes that Checkout page, and every billing cycle after the
 *   first is entirely Stripe's own clock - GatewayForce learns about it from the same
 *   PayForceWebhookResourceGuest webhook every other Stripe event posts to, not by polling or scheduling
 *   anything here.
 *
 * ONLY STRIPE IS WIRED, LIKE PayForceGatewayService.refund()
 *   Subscriptions are a Stripe Billing concept with no agreed cross-gateway shape, so a merchant on
 *   another gateway is told so plainly rather than being handed a silently-broken flow.
 *
 * SHARING
 *   `with sharing`, per UNIVERSAL RULE 8 (see PayForceScheduledPaymentService). startRecurringPayment
 *   and cancelRecurringPayment are only ever called by an authenticated internal user setting up or
 *   cancelling a subscription against a record they are looking at. getRecurringCheckoutUrl is the one
 *   a signed-in Community payer calls, from payforceCheckout - and it reads only Payment_Link__c,
 *   which `with sharing` is exactly what makes safe: the Customer Community sharing set shares that
 *   object on Payer_Account__c, so the query returns the payer's own link and nobody else's.
 *
 *   It deliberately does not read Recurring_Payment__c. Nothing shares that object to a Customer
 *   Community licence - it is externalSharingModel Private with no Account lookup for a sharing set
 *   to match - and `without sharing` does not rescue it either, which was measured against this org
 *   rather than assumed. The Stripe URL the payer needs is therefore copied onto the link itself at
 *   setup, in Payment_Link__c.Checkout_Url__c. The inbound webhook that reacts to Stripe's own billing
 *   events is PayForceWebhookResourceGuest itself, `without sharing` - the same one endpoint every Stripe
 *   event posts to, one-time and recurring alike.
 *
 * WHY A COMMUNITY LINK ROUTES THROUGH /link BUT A GUEST LINK DOES NOT
 *   PayForceLinkService.checkoutUrl already faces this choice for the one-time flow and answers it the
 *   same way: a Community payer can be sent through the GatewayForce-hosted site (audience=community),
 *   authenticated by the platform's own Requires-Login gate on Checkout, and land on a page that already
 *   knows their identity. A Guest cannot - payforceLinkLanding's Guest branch has no Checkout to send
 *   them to yet (see its own header) - so a Guest recurring link keeps going straight to Stripe's own
 *   hosted Checkout page exactly as it always has. Nothing about the Guest path changes here.
 */
public with sharing class PayForceRecurringPaymentService {
    private static final String DEFAULT_CURRENCY = 'USD';

    // ================================================================================
    // DEPLOYED PICKLIST VALUES
    // Recurring_Payment__c.Frequency__c and Recurring_Payment__c.Status__c are restricted, so an
    // unrecognised value is rejected by the platform rather than silently stored.
    // ================================================================================

    private static final String REQUEST_STATUS_SENT = 'Sent';
    private static final String RECURRING_STATUS_PENDING = 'Pending Setup';
    private static final String RECURRING_STATUS_CANCELLED = 'Cancelled';
    private static final String PAYMENT_TYPE_RECURRING = 'Recurring';
    private static final String LINK_STATUS_ACTIVE = 'Active';

    private static final Set<String> FREQUENCIES = new Set<String>{ 'Monthly', 'Half-Yearly', 'Yearly' };

    private static final String NO_MERCHANT_MESSAGE = 'No merchant is set up yet. Finish the Configuration Hub first.';
    private static final String BAD_AMOUNT_MESSAGE = 'Enter an amount greater than zero.';
    private static final String BAD_FREQUENCY_MESSAGE = 'Choose a billing frequency.';
    private static final String BAD_EMAIL_MESSAGE = 'Enter a valid email address.';
    private static final String NOT_FOUND_MESSAGE = 'That recurring payment no longer exists, or you do not have access to it.';

    /**
     * Refused up front rather than emailed as a link that cannot work.
     *
     * A Community link is only openable by the Experience Cloud user whose account owns it - see
     * payerAccountFor - so an address belonging to no such user produces a link its recipient is told
     * they may not open, minted after Stripe has already opened a live Checkout Session for it. The
     * point of setup is the only place the merchant can still do something about that.
     */
    private static final String NO_COMMUNITY_ACCOUNT_MESSAGE =
        'That address does not belong to a Community user in this org, so nobody could sign in to pay it. ' +
        'Pick a Community user from the list, or send this one as a Guest link instead.';

    /**
     * Word for word PayForceCheckoutController.NO_ACCESS_MESSAGE. The payer meets the same wall for
     * the same reason - their account does not own this link - and nothing about a subscription makes
     * it a different problem to them, so it must not read as a different one.
     */
    private static final String NO_LINK_ACCESS_MESSAGE =
        'This payment is not available to the account you are signed in with. ' +
        'Sign in with the account the payment was sent to, or ask the sender to give that account access.';

    /** Same wording the Recurring_Payment__c status guard used to produce, now raised from the link. */
    private static final String ALREADY_SET_UP_MESSAGE =
        'This recurring payment has already been set up, or is no longer active.';

    /** Namespaced when deployed, unprefixed in source - see PayForceLinkService.checkoutUrl. */
    private static final String INTERNAL_CHECKOUT_PATH = '/lightning/n/GatewayForce__PayForce_Checkout';

    /**
     * The Community landing route every other GatewayForce-hosted link uses - same value as
     * PayForceLinkService.LANDING_PATH. Not imported from there: see the class header on why this
     * class builds its own copy of that logic rather than reusing PayForceLinkService's private
     * helpers.
     */
    private static final String COMMUNITY_LANDING_PATH = '/link';

    // ================================================================================
    // WRAPPER
    // ================================================================================

    public class RecurringPaymentResult {
        @AuraEnabled public Id recurringPaymentId;
        @AuraEnabled public Id paymentRequestId;
        @AuraEnabled public Id paymentLinkId;
        @AuraEnabled public String checkoutUrl;
        @AuraEnabled public String frequency;
        @AuraEnabled public Decimal amount;
        @AuraEnabled public String currencyCode;
        @AuraEnabled public String deliveryNote;
    }

    // ================================================================================
    // startRecurringPayment
    // ================================================================================

    /**
     * @param recordId    the record the subscription is being raised from. Null is allowed - the app
     *                    page has no record - producing an unattached request, same as generateLink.
     * @param frequency   Monthly, Half-Yearly or Yearly - Recurring_Payment__c.Frequency__c.
     * @param email       where the checkout link is emailed, and the address Stripe bills going forward.
     * @param sendToType  'Community' or anything else (including null/blank, read as 'Guest') - exactly
     *                    the same contract as PayForceLinkService.generateLink's own sendToType. Decides
     *                    both Payment_Link__c.Recipient_User_Type__c and which URL is actually emailed;
     *                    see the class header for why the two audiences are delivered differently.
     *
     * ORDER OF OPERATIONS - CALLOUT BEFORE ANY DML
     *   The Stripe callout happens first, before a single record is inserted. Apex refuses a callout
     *   once there is uncommitted DML pending in the same transaction ("You have uncommitted work
     *   pending"), so creating Payment_Request__c/Recurring_Payment__c first and only then asking
     *   Stripe to open a Checkout Session - the sequence the correlating metadata would otherwise
     *   want - is not legal in one transaction. PayForceCheckoutController.authorizePayment already
     *   settled this the same way: query, then callout, then DML, in that order. Correlating the
     *   later checkout.session.completed webhook back to this record therefore does not use Stripe
     *   metadata (which would need an Id that does not exist yet) - it uses the Checkout Session id
     *   itself, stamped onto Recurring_Payment__c.Stripe_Checkout_Session_Id__c at insert time and
     *   looked up by PayForceRecurringWebhookEventHandler.applyCheckoutCompleted.
     *
     *   One consequence: if Stripe refuses the session, nothing is written at all - there is no
     *   half-created record to clean up or retry from, the same way PayForceCheckoutController.startCheckout
     *   leaves no trace of a session Stripe never opened.
     */
    @AuraEnabled
    public static RecurringPaymentResult startRecurringPayment(
        Id recordId, Decimal amount, String currencyCode, String frequency, String description, String email,
        String sendToType
    ) {
        if (amount == null || amount <= 0) {
            throw userError(BAD_AMOUNT_MESSAGE);
        }
        if (!FREQUENCIES.contains(frequency)) {
            throw userError(BAD_FREQUENCY_MESSAGE);
        }
        if (String.isBlank(email) || !Pattern.matches('^[^\\s@]+@[^\\s@]+\\.[^\\s@]+$', email)) {
            throw userError(BAD_EMAIL_MESSAGE);
        }

        Merchant__c merchant = PayForceLinkService.defaultMerchant();
        if (merchant == null) {
            throw userError(NO_MERCHANT_MESSAGE);
        }

        Gateway_Connection__c gateway = resolveStripeGateway(merchant.Id);

        Decimal booked = amount.setScale(2, System.RoundingMode.HALF_UP);
        String resolvedCurrency = resolveCurrency(currencyCode);
        String cleanEmail = email.trim();
        Boolean isCommunity = 'Community'.equalsIgnoreCase(sendToType);

        // A Community payer is only sent through the GatewayForce-hosted site when one is actually
        // configured for this merchant - the same fallback PayForceLinkService.checkoutUrl applies.
        // Guest never looks this up at all: it has nowhere to use it (see the class header).
        Site_Configuration__c communitySite = isCommunity ? activeSiteConfiguration(merchant.Id) : null;

        /*
         * WHO THE PAYMENT BELONGS TO, AS AN ACCOUNT RATHER THAN AN ADDRESS
         *
         * The one thing this flow was missing. A Customer Community licence reaches no
         * Payment_Link__c and no Payment_Request__c on its own - not through sharing rules, not
         * through Apex - and the supported route for that licence is a Sharing Set, which matches on
         * a lookup to the payer's own account. Both objects carry Payer_Account__c for exactly that,
         * and PayForceLinkService.generateLink has always stamped it. This method never did, so a
         * Community payer who signed in as instructed was met with "This payment is not available to
         * the account you are signed in with" from PayForceCheckoutController - correctly, since
         * nothing had ever put the payment on their account.
         *
         * Resolved and refused before the Stripe callout, not after: the callout is the first
         * irreversible thing this method does (see ORDER OF OPERATIONS), and a Checkout Session
         * opened for a link nobody can open is left behind on Stripe with nothing here pointing at it.
         *
         * Only fatal when the link actually goes through the site. With no Site_Configuration__c a
         * Community recipient falls back to Stripe's own hosted URL below exactly as Guest does, and
         * that link never touches the checkout page, so no account has to own it.
         */
        Id payerAccountId = isCommunity ? payerAccountFor(cleanEmail) : null;
        if (communitySite != null && payerAccountId == null) {
            throw userError(NO_COMMUNITY_ACCOUNT_MESSAGE);
        }

        String base = URL.getOrgDomainUrl().toExternalForm() + INTERNAL_CHECKOUT_PATH;
        // Stripe substitutes the real session id into this placeholder on the way back, mirroring
        // PayForceCheckoutController.startCheckout's success URL.
        String success = base + '?c__recurringSession={CHECKOUT_SESSION_ID}';
        String cancel = base + '?c__recurringCancelled=1';
        if (communitySite != null) {
            // A Community payer cannot open an internal Lightning tab, so Stripe sends them back to
            // the same site every other Community link uses instead of the address above.
            String siteBase = normalizedSiteBase(communitySite.Site_URL__c);
            success = siteBase + '/?recurringSetup=success';
            cancel = siteBase + '/?recurringSetup=cancelled';
        }

        // No Payment_Request__c/Recurring_Payment__c Id exists yet - see the method header - so
        // nothing is put in Stripe's metadata here. The description falls back to the merchant name
        // alone for the same reason: Payment_Request__c.Name is an AutoNumber, assigned only on insert.
        PayForceStripeSubscriptionAdapter.SubscriptionSessionResult session =
            PayForceStripeSubscriptionAdapter.createCheckoutSession(
                gateway.Named_Credential_API_Name__c, booked, resolvedCurrency, frequency,
                describeFor(merchant, description), success, cancel, cleanEmail, null, null
            );

        if (!session.success) {
            throw userError('Could not start the subscription: ' +
                (String.isBlank(session.errorMessage) ? 'Stripe did not return a checkout link.' : session.errorMessage));
        }

        Payment_Request__c request = new Payment_Request__c(
            Merchant__c = merchant.Id,
            Amount__c = booked,
            Message__c = description,
            Status__c = REQUEST_STATUS_SENT,
            Delivery_Channel__c = 'Email',
            Recipient_Email__c = cleanEmail,
            Payment_Type__c = PAYMENT_TYPE_RECURRING,
            Sent_Date__c = System.now()
        );
        if (recordId != null) {
            request.Related_Record_Id__c = String.valueOf(recordId);
        }
        // Null for Guest, and for a Community recipient with no site to send them to - neither has an
        // account that needs to reach this row.
        request.Payer_Account__c = payerAccountId;
        insert request;

        Recurring_Payment__c recurring = new Recurring_Payment__c(
            Merchant__c = merchant.Id,
            Payment_Request__c = request.Id,
            Frequency__c = frequency,
            Status__c = RECURRING_STATUS_PENDING,
            Amount__c = booked,
            Currency__c = resolvedCurrency,
            Recipient_Email__c = cleanEmail,
            Description__c = description,
            Stripe_Checkout_Session_Id__c = session.sessionId,
            Checkout_Url__c = session.url
        );
        if (recordId != null) {
            recurring.Related_Record_Id__c = String.valueOf(recordId);
        }
        insert recurring;

        /*
         * Payment_Link__c reused as the record of "the link raised for this request", the way
         * generateLink always pairs one with its Payment_Request__c. Link_Token__c is stamped with
         * the Stripe Checkout Session id rather than a fresh platform token.
         *
         * For Guest this token is record-keeping only - the payer goes straight to Stripe's own
         * hosted page, and PayForceCheckoutController.findLinkByToken never looks it up. For
         * Community it is exactly what does get looked up: the audience=community link built below
         * carries this same session id as its t= parameter, and getCheckoutContext resolves it
         * through this row precisely as it would any other Payment_Link__c token.
         *
         * Link_Token_URL__c is deliberately left unset: it is a Url field capped at 255 characters for
         * the much shorter links the rest of the platform generates, and Stripe's own hosted Checkout
         * URLs regularly exceed that. Checkout_Url__c - a 4000-character text area added for this -
         * carries it instead, and that copy is what getRecurringCheckoutUrl hands back: it is the only
         * one a Community payer can read, since the sharing set reaches Payment_Link__c and nothing
         * reaches Recurring_Payment__c. Recurring_Payment__c.Checkout_Url__c stays the authoritative
         * record of what Stripe actually opened.
         */
        Payment_Link__c link = new Payment_Link__c(
            Merchant__c = merchant.Id,
            Payment_Request__c = request.Id,
            Link_Token__c = session.sessionId,
            Status__c = LINK_STATUS_ACTIVE,
            Delivery_Channel__c = 'Email',
            Recipient_User_Type__c = isCommunity ? 'Community' : 'Guest',
            // Same account as the request. Both objects carry it because a Sharing Set is declared
            // per object, and the checkout reads both - see PayForceLinkService.generateLink.
            Payer_Account__c = payerAccountId,
            Checkout_Url__c = session.url,
            Use_Count__c = 0,
            Max_Allowed_Uses__c = 1
        );
        if (communitySite != null) {
            link.Site_Configuration__c = communitySite.Id;
        }
        insert link;

        /*
         * What actually gets emailed. Guest keeps going straight to Stripe's own hosted Checkout
         * page, unchanged. A Community payer instead gets the same GatewayForce-hosted /link page
         * every other Community link uses - Site_Configuration__c.Site_URL__c, audience=community
         * exactly as PayForceLinkService.checkoutUrl/linkQuery build it - plus kind=recurring, which
         * is what tells payforceCheckout to send "Pay Securely" straight to the Stripe Checkout URL
         * already created above (via getRecurringCheckoutUrl) instead of minting a fresh one-time
         * session through PayForceCheckoutController.startCheckout, which would be the wrong call
         * for a Stripe Billing subscription.
         */
        String deliveredUrl = session.url;
        if (communitySite != null) {
            String siteBase = normalizedSiteBase(communitySite.Site_URL__c);
            /*
             * id names the record the payer is paying FOR - the same thing
             * PayForceLinkService.linkQuery puts there, and the same thing that lands in
             * Payment_Request__c.Related_Record_Id__c a few lines above.
             *
             * It used to carry request.Id instead, which is a different record entirely.
             * payforceCheckout compares the id in the address against the context's
             * relatedRecordId and refuses the page when they disagree - deliberately, since a
             * mismatch means the address was edited. So every recurring link raised FROM a record
             * arrived at "This payment link is not valid." after the payer had signed in, with a
             * link the server considered perfectly good. Only links raised from the app page
             * survived, because those have no related record for the guard to compare against.
             *
             * Omitted entirely when there is no record, exactly as linkQuery omits it: absent is
             * what the guard reads as "nothing claimed", and an empty id= is not the same thing.
             */
            String recordQuery = (recordId == null)
                ? ''
                : 'id=' + EncodingUtil.urlEncode(String.valueOf(recordId), 'UTF-8') + '&';
            deliveredUrl = siteBase + COMMUNITY_LANDING_PATH + '?' + recordQuery +
                't=' + EncodingUtil.urlEncode(session.sessionId, 'UTF-8') +
                '&audience=community&kind=recurring';
        }

        RecurringPaymentResult out = new RecurringPaymentResult();
        out.recurringPaymentId = recurring.Id;
        out.paymentRequestId = request.Id;
        out.paymentLinkId = link.Id;
        out.checkoutUrl = deliveredUrl;
        out.frequency = frequency;
        out.amount = booked;
        out.currencyCode = resolvedCurrency;
        out.deliveryNote = sendCheckoutEmail(merchant, cleanEmail, deliveredUrl, booked, resolvedCurrency, frequency, description);

        PayForceAuditLogger.log(
            'Create',
            recurring.Id,
            'Recurring_Payment__c',
            'Recurring payment of ' + resolvedCurrency + ' ' + booked.format() + ' (' + frequency +
                ') set up and a Stripe checkout link sent to start it. ' + out.deliveryNote
        );

        return out;
    }

    // ================================================================================
    // getRecurringCheckoutUrl
    // ================================================================================

    /**
     * The Stripe Checkout URL already created for this subscription - never a new one.
     *
     * Called by payforceCheckout's "Pay Securely" button for a link whose kind is recurring, in
     * place of PayForceCheckoutController.startCheckout: that method mints a fresh one-time
     * PaymentIntent Checkout Session, which is the wrong call entirely for a Stripe Billing
     * subscription that already has its own session.
     *
     * READS THE LINK, NOT THE SUBSCRIPTION
     *   Everything it needs is on Payment_Link__c, and that is not a convenience - it is the only
     *   object in this flow a Community payer can reach. The Customer Community sharing set shares
     *   Payment_Link__c on Payer_Account__c; Recurring_Payment__c is externalSharingModel Private
     *   with no Account lookup for any sharing set to match, so the payer sees no row there at all,
     *   and an earlier `without sharing` read of it was measured returning nothing for that licence
     *   too. The Stripe URL is therefore copied onto the link at setup (see startRecurringPayment).
     *
     *   Reading the link is also the access check, and the same one
     *   PayForceCheckoutController.findLinkByToken makes: holding the token proves the payer was
     *   sent this link, and the sharing set is what proves it is theirs.
     *
     *   The two validity rules below are the link's own, the same ones the checkout page already
     *   applied before it rendered the button. Spending the link is what now says "already set up":
     *   PayForceRecurringWebhookEventHandler.applyCheckoutCompleted marks it used when Stripe confirms
     *   the subscription started, because the Recurring_Payment__c.Status__c that used to say so is
     *   invisible to the payer.
     */
    @AuraEnabled(cacheable=true)
    public static String getRecurringCheckoutUrl(String linkToken) {
        if (String.isBlank(linkToken)) {
            throw userError(NOT_FOUND_MESSAGE);
        }
        String token = linkToken.trim();

        List<Payment_Link__c> links = [
            SELECT Status__c, Use_Count__c, Max_Allowed_Uses__c, Checkout_Url__c
            FROM Payment_Link__c
            WHERE Link_Token__c = :token
            LIMIT 1
        ];
        if (links.isEmpty()) {
            throw userError(NO_LINK_ACCESS_MESSAGE);
        }

        Payment_Link__c link = links[0];
        if (link.Status__c != LINK_STATUS_ACTIVE) {
            throw userError(ALREADY_SET_UP_MESSAGE);
        }
        if (link.Max_Allowed_Uses__c != null &&
            (link.Use_Count__c == null ? 0 : link.Use_Count__c) >= link.Max_Allowed_Uses__c) {
            throw userError(ALREADY_SET_UP_MESSAGE);
        }
        if (String.isBlank(link.Checkout_Url__c)) {
            throw userError(NOT_FOUND_MESSAGE);
        }
        return link.Checkout_Url__c;
    }

    // ================================================================================
    // cancelRecurringPayment
    // ================================================================================

    /** Cancels the Stripe subscription, if one was ever created, and moves the record to Cancelled. */
    @AuraEnabled
    public static void cancelRecurringPayment(Id recurringPaymentId) {
        if (recurringPaymentId == null) {
            throw userError('Select a recurring payment first.');
        }

        List<Recurring_Payment__c> found = [
            SELECT Id, Status__c, Stripe_Subscription_Id__c, Merchant__c
            FROM Recurring_Payment__c
            WHERE Id = :recurringPaymentId
            LIMIT 1
        ];
        if (found.isEmpty()) {
            throw userError(NOT_FOUND_MESSAGE);
        }
        Recurring_Payment__c recurring = found[0];

        // A subscription that never finished Checkout has no Stripe subscription id yet - there is
        // nothing on Stripe's side to cancel, only the local record to close out.
        if (String.isNotBlank(recurring.Stripe_Subscription_Id__c)) {
            Gateway_Connection__c gateway = resolveStripeGateway(recurring.Merchant__c);
            PayForceStripeSubscriptionAdapter.SubscriptionResult result = PayForceStripeSubscriptionAdapter.cancelSubscription(
                gateway.Named_Credential_API_Name__c, recurring.Stripe_Subscription_Id__c
            );
            if (!result.success) {
                throw userError('Could not cancel the subscription with Stripe: ' +
                    (String.isBlank(result.errorMessage) ? 'unknown error.' : result.errorMessage));
            }
        }

        update new Recurring_Payment__c(
            Id = recurringPaymentId, Status__c = RECURRING_STATUS_CANCELLED, Cancelled_Date__c = Date.today()
        );
        PayForceAuditLogger.log('Update', recurringPaymentId, 'Recurring_Payment__c', 'Recurring payment cancelled.');
    }

    // ================================================================================
    // HELPERS
    // ================================================================================

    /**
     * The merchant's active Experience Cloud site, if one is configured - only ever consulted for a
     * Community-targeted link. Deliberately a separate query rather than a call into
     * PayForceLinkService's private checkoutUrl/activeSiteConfigId: see the class header on why this
     * class does not reach into that one's private surface.
     */
    private static Site_Configuration__c activeSiteConfiguration(Id merchantId) {
        List<Site_Configuration__c> sites = [
            SELECT Id, Site_URL__c
            FROM Site_Configuration__c
            WHERE Merchant__c = :merchantId AND Is_Active__c = TRUE AND Site_URL__c != NULL
            ORDER BY LastModifiedDate DESC
            LIMIT 1
        ];
        return sites.isEmpty() ? null : sites[0];
    }

    /**
     * The account behind a Community recipient, so a Sharing Set has something to match.
     *
     * PayForceLinkService.payerAccountFor answers the same question for a one-time link and is
     * deliberately not called - it is private, and this class does not reach into that one's private
     * surface (see the class header). The lookup is widened in one way that matters here. That flow
     * takes its addresses from a picker of Community users, so the address is always a Contact's own;
     * this one also accepts a typed address, and the address a merchant reaches for is often the
     * Experience Cloud username, which is frequently not an email address at all and matches no
     * Contact. Both are tried before giving up, so a link is refused only when there is genuinely no
     * user behind the address.
     *
     * Returns null when nothing resolves. The caller decides what that means: fatal for a link going
     * through the site, irrelevant for one falling back to Stripe's own URL.
     */
    private static Id payerAccountFor(String email) {
        if (String.isBlank(email)) {
            return null;
        }
        String address = email.trim();
        for (Contact contact : [
            SELECT AccountId FROM Contact WHERE Email = :address AND AccountId != NULL LIMIT 1
        ]) {
            return contact.AccountId;
        }
        for (User portalUser : [
            SELECT Contact.AccountId
            FROM User
            WHERE (Username = :address OR Email = :address)
              AND ContactId != NULL
              AND IsActive = TRUE
            LIMIT 1
        ]) {
            return portalUser.Contact.AccountId;
        }
        return null;
    }

    /** Same normalisation PayForceLinkService.checkoutUrl applies to the same field. */
    private static String normalizedSiteBase(String siteUrl) {
        String base = siteUrl.trim().removeEnd('/');
        if (!base.startsWithIgnoreCase('http')) {
            base = 'https://' + base;
        }
        return base;
    }

    /** As PayForceGatewayService.refund() requires Stripe - subscriptions are a Stripe Billing concept. */
    private static Gateway_Connection__c resolveStripeGateway(Id merchantId) {
        Gateway_Connection__c gateway;
        try {
            gateway = PayForceGatewayService.resolveActiveGateway(merchantId);
        } catch (PayForceGatewayService.GatewayException e) {
            throw userError(e.getMessage());
        }
        if (!PayForceStripeAdapter.GATEWAY_NAME.equalsIgnoreCase(gateway.Gateway_Name__c)) {
            throw userError(
                'Recurring payments through GatewayForce are only wired for Stripe. This merchant is on ' +
                    gateway.Gateway_Name__c + '.'
            );
        }
        return gateway;
    }

    /**
     * AuraHandledException.getMessage() returns a generic "Script-thrown exception" placeholder
     * unless setMessage() is also called - see PayForceConfigController.asUserError for the same
     * established pattern elsewhere in this codebase.
     */
    private static AuraHandledException userError(String message) {
        AuraHandledException ex = new AuraHandledException(message);
        ex.setMessage(message);
        return ex;
    }

    /**
     * What the payer sees as the line item on the Stripe Checkout page. Mirrors
     * PayForceCheckoutController.describeFor, but pairs the merchant with the caller's own
     * description rather than a Payment_Request__c Name - see the method header on startRecurringPayment
     * for why the request does not exist yet at the point this is built.
     */
    private static String describeFor(Merchant__c merchant, String description) {
        if (String.isNotBlank(merchant?.Name) && String.isNotBlank(description)) {
            return merchant.Name + ' - ' + description;
        }
        return String.isNotBlank(merchant?.Name) ? merchant.Name : 'Recurring payment';
    }

    private static String resolveCurrency(String currencyCode) {
        return String.isBlank(currencyCode) ? DEFAULT_CURRENCY : currencyCode.trim().toUpperCase();
    }

    /**
     * Emails the Stripe checkout link that starts the subscription. Styled the same way
     * PayForceLinkService.deliver() emails a one-off link - plain text, sent after every record has
     * already committed - but kept as its own method rather than calling into that private helper,
     * since deliver() also stamps Payment_Request__c.Status__c/Sent_Date__c in a way tuned for the
     * one-off flow (this request is stamped Sent up front, at insert, instead).
     */
    private static String sendCheckoutEmail(
        Merchant__c merchant, String recipient, String checkoutUrl,
        Decimal amount, String currencyCode, String frequency, String description
    ) {
        String subject = 'Set up your recurring payment to ' + merchant.Name;
        String body =
            'Hello,\n\n' +
            merchant.Name + ' has requested a recurring payment of ' +
            currencyCode + ' ' + amount.setScale(2).format() + ', billed ' + frequency.toLowerCase() + '.\n\n' +
            (String.isBlank(description) ? '' : description + '\n\n') +
            'Set it up securely here:\n' + checkoutUrl + '\n\n' +
            'You will be charged automatically each billing period until this is cancelled. If you were ' +
            'not expecting this, you can ignore it. No card details are ever stored by ' + merchant.Name + '.\n';

        Messaging.SingleEmailMessage mail = new Messaging.SingleEmailMessage();
        mail.setToAddresses(new List<String>{ recipient });
        mail.setSubject(subject);
        mail.setPlainTextBody(body);
        mail.setSaveAsActivity(false);

        try {
            List<Messaging.SendEmailResult> results =
                Messaging.sendEmail(new List<Messaging.SingleEmailMessage>{ mail }, false);
            if (!results.isEmpty() && results[0].isSuccess()) {
                return 'Sent to ' + recipient + '.';
            }
            String reason = (results.isEmpty() || results[0].getErrors().isEmpty())
                ? 'the platform rejected it'
                : results[0].getErrors()[0].getMessage();
            return 'The checkout link was created but the email did not go out: ' + reason +
                ' Copy the link and send it yourself.';
        } catch (Exception e) {
            return 'The checkout link was created but the email did not go out: ' + e.getMessage() +
                ' Copy the link and send it yourself.';
        }
    }
}