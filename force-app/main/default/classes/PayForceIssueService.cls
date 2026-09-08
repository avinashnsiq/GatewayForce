/**
 * PayForceIssueService
 * --------------------
 * The Raise Issue flow. A payer or an agent reports a problem against a payment; GatewayForce turns that
 * report into a standard `Case`, links the Case back to the payment, audits it, and tells the
 * notification service about it. Closing the issue runs back through the same door.
 *
 * PUBLIC SURFACE
 *   raiseIssue(paymentId, issueType, priority, description, contactEmail) -> the created Case
 *   resolveIssue(caseId, resolutionNote)                                  -> the closed Case
 *   issuesForPayment(paymentId)                                           -> the issues on a payment
 *
 * All three are plain Apex, not `@AuraEnabled`. PayForceIssueController is the LWC-facing adapter and
 * is the only place that speaks AuraHandledException; everything in here throws
 * PayForceIssueException with a message already safe to show a user, so the same logic is reusable
 * from a trigger, a queueable or a Flow-invocable without dragging the UI exception type along.
 *
 * WHY THE ISSUE IS A STANDARD CASE
 *   Support already lives on Case: queues, entitlements, escalation rules, email-to-case and the
 *   Service Console all work on it out of the box, and none of that is worth reinventing on a custom
 *   object. The link is a new lookup on the payment - `Payment__c.Case__c`, Lookup to Case,
 *   relationshipName `PayForce_Payments`, deleteConstraint SetNull - shipped with this unit under
 *   objects/Payment__c/fields/Case__c.field-meta.xml. SetNull matters: deleting a Case must never
 *   cascade into deleting a payment record.
 *
 *   ONE LINK, SO AT MOST ONE OPEN ISSUE PER PAYMENT. The link is a single lookup held on the payment,
 *   which is the shape the contract fixes. Raising a second issue against the same payment therefore
 *   repoints Payment__c.Case__c at the newer Case: both Cases still exist and both are still in the
 *   support queue, but only the newest one is reachable from the payment. `issuesForPayment` returns
 *   a List anyway, because that is the shape the UI contract fixes and because the day this becomes a
 *   junction object the callers do not have to change. Today that list holds nought or one row.
 *
 * ISSUE TYPES ARE RESTRICTED IN APEX, NOT ON A PICKLIST
 *   Case.Type is a standard picklist this unit does not own and must not repurpose, so the five legal
 *   issue types - Payment Not Received, Wrong Amount, Duplicate Charge, Refund Request, Other - are
 *   enforced here in Apex and travel in the Case Subject and Description. Matching is
 *   case-insensitive and the canonical casing is what gets stored, so "wrong amount" is accepted and
 *   written as "Wrong Amount". Anything else is refused by name, listing what is legal.
 *
 * CASE ORIGIN - READ THIS BEFORE CHANGING resolveOrigin()
 *   The contract fixes Origin as `GatewayForce Portal`. Case.Origin is a STANDARD picklist whose shipped
 *   value set is Phone, Email and Web, and the platform rejects a value that is not on it - so
 *   hardcoding the string would turn every raised issue into an INSERT failure in any org where an
 *   administrator has not yet added the value. The value is therefore resolved against the deployed
 *   picklist at runtime through a field-token describe: `GatewayForce Portal` when it is deployed, `Web`
 *   when it is not, and null when neither is, so the org default applies rather than the insert
 *   failing. Add the value to Case.Origin and this class starts using it with no code change.
 *
 *   This unit deliberately does not ship a Case.Origin field file. Overwriting a standard picklist's
 *   value set from source risks removing values other teams depend on, and Case is not one of the 17
 *   objects this project owns.
 *
 * WHERE THE RESOLUTION NOTE GOES
 *   Case has no standard resolution field - the writable standard text on it is Subject and
 *   Description. The note is therefore appended to Description under a timestamped, attributed
 *   heading rather than overwriting anything, so the payer's original words survive alongside the
 *   answer. Description is capped at 32000 characters; when an append would breach that, the OLDEST
 *   text is trimmed and the newest note is kept whole, because a truncated resolution is worse than a
 *   truncated history.
 *
 * CLOSING A CASE
 *   `Closed` is the shipped closed status, but an org can rename it or add its own. The closed status
 *   is resolved once per transaction from the `CaseStatus` standard object - the first entry with
 *   IsClosed true, preferring one actually called Closed - and falls back to the literal `Closed` if
 *   that read fails. Case.IsClosed itself is derived from Status and is never written directly.
 *
 * NOTIFICATIONS NEVER BREAK THE BUSINESS TRANSACTION
 *   raiseIssue calls PayForceNotificationService.notifyIssueRaised and resolveIssue calls
 *   notifyIssueResolved, exactly as the contract specifies for the resolve side. Both calls sit
 *   behind their own try/catch and run AFTER the Case and its link are committed, so a notification
 *   that fails leaves a raised or resolved issue behind rather than rolling one back. UNIT 6 states
 *   the same rule from its own side; this is the caller honouring it.
 *
 * ATOMICITY
 *   raiseIssue writes two records that only make sense together: the Case, and the link on the
 *   payment. A savepoint is taken before the Case insert and rolled back if the link cannot be
 *   written, so the flow can never leave a Case nobody can find from the payment it is about. The
 *   audit row and the notification are deliberately outside that boundary - they are written after
 *   the pair has succeeded.
 *
 * NAMESPACE
 *   The org carries the GatewayForce prefix. Every field read here is direct, statically compiled
 *   field access (`payment.Merchant__r.Name`, `theCase.CaseNumber`) - never
 *   getPopulatedFieldsAsMap(), never sObject.get('Field__c') and never a Schema.getGlobalDescribe()
 *   lookup by bare name, all three of which are keyed GatewayForce__Field__c in this org and would
 *   silently miss. The one describe in the class is `Case.Origin.getDescribe()`, taken through the
 *   compile-time field TOKEN on a standard object, which carries no prefix and cannot be confused by
 *   one.
 *
 * BULK AND LIMITS
 *   Every method here is a single-record entry point with a fixed cost and no query, DML or callout
 *   inside any loop (UNIVERSAL RULE 1). raiseIssue: one payment query, one Case insert, one payment
 *   update, one Case re-query, plus the audit row and the notification. resolveIssue: one Case query,
 *   at most one CaseStatus query cached per transaction, one update, one re-query, plus the audit row
 *   and the notification. issuesForPayment: two queries, whatever happens.
 *
 * SECURITY
 *   Reads and writes run through WITH USER_MODE / AccessLevel.USER_MODE, so field-level security is
 *   enforced on top of sharing. No card number, CVV, expiry or gateway secret is read, written,
 *   logged or transmitted anywhere in this class, and no gateway token is copied into the Case body.
 *   The reporter's email address is stored on the Case where support needs it, but the audit trail
 *   records only that an address was supplied - an audit log is read far more widely than a Case, and
 *   it does not need the payer's contact details to establish who did what.
 *
 * SHARING
 *   `with sharing`, per UNIVERSAL RULE 8. Every caller is an authenticated user acting on payments
 *   they can already see; the sharing rules on Payment__c and on Case are what decide that, and this
 *   class must not widen either.
 */
public with sharing class PayForceIssueService {
    // ================================================================================
    // EXCEPTION
    // ================================================================================

    /**
     * Every refusal this class makes. The message is written for a human and is safe to show one
     * unedited - PayForceIssueController copies it straight into an AuraHandledException.
     */
    public class PayForceIssueException extends Exception {
    }

    // ================================================================================
    // DEPLOYED AND CONTRACTED VALUES
    // ================================================================================

    /**
     * The five legal issue types, fixed by the backend contract and enforced here rather than by a
     * picklist - see the class header. Read-only: never mutate this set from a caller.
     */
    public static final Set<String> ISSUE_TYPES = new Set<String>{
        'Payment Not Received',
        'Wrong Amount',
        'Duplicate Charge',
        'Refund Request',
        'Other'
    };

    /**
     * The three priorities the contract maps from, and the three values the shipped Case.Priority
     * picklist carries. Read-only.
     */
    public static final Set<String> PRIORITIES = new Set<String>{ 'High', 'Medium', 'Low' };

    /** Used when the caller leaves priority blank. Also the shipped Case.Priority default. */
    private static final String DEFAULT_PRIORITY = 'Medium';

    /** The Origin the contract asks for. Applied only when the deployed picklist carries it. */
    private static final String PREFERRED_ORIGIN = 'GatewayForce Portal';

    /** Applied when GatewayForce Portal is not deployed. Present in the shipped Case.Origin value set. */
    private static final String FALLBACK_ORIGIN = 'Web';

    /** Preferred closed status, and the fallback when CaseStatus cannot be read. */
    private static final String CLOSED_STATUS = 'Closed';

    // ================================================================================
    // FIELD LENGTHS AND AUDIT CONSTANTS
    // ================================================================================

    /** Deployed length of the standard Case.Subject. */
    private static final Integer SUBJECT_MAX_LENGTH = 255;

    /** Deployed length of the standard Case.Description long text area. */
    private static final Integer DESCRIPTION_MAX_LENGTH = 32000;

    /** Deployed length of the standard Case.SuppliedEmail. */
    private static final Integer SUPPLIED_EMAIL_MAX_LENGTH = 80;

    /** Longest free text this class copies into an audit row, so one caller cannot flood the trail. */
    private static final Integer AUDIT_NOTE_MAX_LENGTH = 500;

    /** Currency scale on Payment__c.Amount__c. */
    private static final Integer MONEY_SCALE = 2;

    /**
     * Audit_Log__c.Event_Type__c is a restricted picklist whose deployed values are Create, Update,
     * Delete, Login, Gateway Config Change, Credential Rotation, Refund Approval, Payment Processed,
     * Webhook Received and Other. The contract fixes Other for both sides of this flow.
     */
    private static final String AUDIT_EVENT_OTHER = 'Other';

    /** Written into Audit_Log__c.Affected_Object__c. The issue IS a Case, so that is what is named. */
    private static final String CASE_OBJECT_API_NAME = 'Case';

    // ================================================================================
    // TEXT
    // ================================================================================

    private static final String SUBJECT_TEMPLATE = 'GatewayForce issue: {0} on {1}';

    private static final String PAYMENT_REFERENCE_HEADING = '--- GatewayForce payment reference ---';

    private static final String NO_DESCRIPTION_GIVEN = 'No description was supplied by the reporter.';

    private static final String NO_RESOLUTION_NOTE = 'No resolution note was supplied.';

    private static final String NOT_RECORDED = 'not recorded';

    // Refusals. Every one of these is shown to a user verbatim, so none of them names a record the
    // user cannot see, and none of them echoes anything the user typed except a value this class has
    // already checked against a closed list.
    private static final String PAYMENT_ID_REQUIRED_MESSAGE = 'Select a payment before raising an issue against it.';

    private static final String PAYMENT_NOT_FOUND_MESSAGE = 'That payment no longer exists, or you do not have access to it.';

    private static final String PAYMENT_LOAD_FAILED_MESSAGE = 'That payment could not be loaded. Please try again, and contact your administrator if it keeps failing.';

    private static final String ISSUE_TYPE_REQUIRED_TEMPLATE = 'Choose an issue type. The valid types are: {0}.';

    private static final String UNKNOWN_ISSUE_TYPE_TEMPLATE = 'The value "{0}" is not a valid issue type. Choose one of: {1}.';

    private static final String UNKNOWN_PRIORITY_TEMPLATE = 'The value "{0}" is not a valid priority. Choose one of: {1}.';

    private static final String INVALID_EMAIL_TEMPLATE = 'The contact email address "{0}" is not a valid email address.';

    private static final String RAISE_FAILED_MESSAGE = 'That issue could not be raised. Please try again, and contact your administrator if it keeps failing.';

    private static final String LINK_FAILED_MESSAGE = 'That issue could not be linked to its payment, so nothing was saved. Please try again, and contact your administrator if it keeps failing.';

    private static final String CASE_ID_REQUIRED_MESSAGE = 'Select an issue before resolving it.';

    private static final String CASE_NOT_FOUND_MESSAGE = 'That issue no longer exists, or you do not have access to it.';

    private static final String CASE_LOAD_FAILED_MESSAGE = 'That issue could not be loaded. Please try again, and contact your administrator if it keeps failing.';

    private static final String ALREADY_CLOSED_TEMPLATE = 'That issue is already closed. Its status is {0}.';

    private static final String RESOLVE_FAILED_MESSAGE = 'That issue could not be resolved. Please try again, and contact your administrator if it keeps failing.';

    private static final String ISSUE_LIST_FAILED_MESSAGE = 'The issues on this payment could not be loaded. Please try again, and contact your administrator if it keeps failing.';

    /**
     * Deliberately permissive: this is a typo guard in front of the platform, not an RFC 5322 parser.
     * The platform validates SuppliedEmail itself and would throw INVALID_EMAIL_ADDRESS, which is not
     * a message to put in front of a payer.
     */
    private static final String EMAIL_PATTERN = '^[a-zA-Z0-9._%+\\-]+@[a-zA-Z0-9.\\-]+\\.[a-zA-Z]{2,}$';

    // ================================================================================
    // PER-TRANSACTION CACHES
    // ================================================================================

    /** Resolved once per transaction - a describe is cheap but not free, and the answer cannot change. */
    private static String cachedOrigin;
    private static Boolean originResolved = false;

    /** Resolved once per transaction so a bulk close does not run one CaseStatus query per Case. */
    private static String cachedClosedStatus;

    // ================================================================================
    // raiseIssue
    // ================================================================================

    /**
     * Raises a support issue against a payment.
     *
     * Refusals, in the order they are checked:
     *   1. no payment selected;
     *   2. no issue type, or an issue type that is not one of the five legal values;
     *   3. a priority that is not High, Medium or Low (blank is not a refusal - it becomes Medium);
     *   4. a contact email that is not shaped like an email address;
     *   5. the payment does not exist, or sharing hides it.
     *
     * The cheap in-memory checks run before the query on purpose: a caller that sent a nonsense issue
     * type should not cost a SOQL query to find that out.
     *
     * NO PAYMENT STATUS GUARD, DELIBERATELY. An issue can be raised against a payment in any status.
     * A Failed payment the payer was charged for anyway, a Pending payment that never completed and a
     * Captured payment for the wrong amount are all real complaints, and refusing any of them would
     * silence the reports this flow exists to collect.
     *
     * @param paymentId    the Payment__c the complaint is about. Required.
     * @param issueType    one of ISSUE_TYPES, matched case-insensitively and stored canonically.
     * @param priority     High, Medium or Low. Blank becomes Medium.
     * @param description  the reporter's own words. Blank is accepted; the payment reference is
     *                     written into the Case Description either way.
     * @param contactEmail where support should reply. Optional. Stored on Case.SuppliedEmail.
     *
     * @return the Case as it now stands, re-queried so CaseNumber - an AutoNumber that does not exist
     *         on the record just inserted - is populated.
     *
     * @throws PayForceIssueException for every refusal above and for a failed write.
     */
    public static Case raiseIssue(Id paymentId, String issueType, String priority, String description, String contactEmail) {
        if (paymentId == null) {
            throw new PayForceIssueException(PAYMENT_ID_REQUIRED_MESSAGE);
        }

        String resolvedType = canonicalIssueType(issueType);
        String resolvedPriority = canonicalPriority(priority);
        String resolvedEmail = validatedEmail(contactEmail);

        Payment__c payment = loadPayment(paymentId);

        Case issue = new Case(
            Subject = truncate(
                fill(SUBJECT_TEMPLATE, new List<String>{ resolvedType, String.valueOf(payment.Name) }),
                SUBJECT_MAX_LENGTH
            ),
            Description = buildDescription(description, payment, resolvedType),
            Priority = resolvedPriority,
            Origin = resolveOrigin(),
            SuppliedEmail = resolvedEmail
        );
        // Status is left unset on purpose so the org's own default open status applies. Guessing a
        // literal here would fail in any org that renamed New.

        // The Case and the link on the payment only make sense as a pair - see the class header.
        System.Savepoint beforeIssue = Database.setSavepoint();

        try {
            Database.insert(issue, AccessLevel.USER_MODE);
        } catch (Exception e) {
            System.debug(
                LoggingLevel.ERROR,
                'PayForceIssueService.raiseIssue could not insert a Case for payment ' +
                    paymentId +
                    ' - ' +
                    e.getTypeName() +
                    ': ' +
                    e.getMessage()
            );
            throw new PayForceIssueException(RAISE_FAILED_MESSAGE);
        }

        try {
            Database.update(new Payment__c(Id = payment.Id, Case__c = issue.Id), AccessLevel.USER_MODE);
        } catch (Exception e) {
            Database.rollback(beforeIssue);
            System.debug(
                LoggingLevel.ERROR,
                'PayForceIssueService.raiseIssue could not link case ' +
                    issue.Id +
                    ' to payment ' +
                    paymentId +
                    ', so the case was rolled back - ' +
                    e.getTypeName() +
                    ': ' +
                    e.getMessage()
            );
            throw new PayForceIssueException(LINK_FAILED_MESSAGE);
        }

        Case saved = loadCase(issue.Id);

        PayForceAuditLogger.log(
            AUDIT_EVENT_OTHER,
            saved.Id,
            CASE_OBJECT_API_NAME,
            'GatewayForce issue ' +
                saved.CaseNumber +
                ' raised against payment ' +
                payment.Name +
                ' (' +
                formatMoney(payment.Amount__c, payment.Currency__c) +
                ', status ' +
                String.valueOf(payment.Status__c) +
                '). Issue type: ' +
                resolvedType +
                '. Priority: ' +
                resolvedPriority +
                '. Contact email supplied: ' +
                (String.isBlank(resolvedEmail) ? 'no' : 'yes') +
                '.'
        );

        notifyRaised(saved.Id);

        return saved;
    }

    // ================================================================================
    // resolveIssue
    // ================================================================================

    /**
     * Closes an issue and records how it was resolved.
     *
     * Refusals:
     *   1. no issue selected;
     *   2. the issue does not exist, or sharing hides it;
     *   3. the issue is already closed - closing a closed Case would restamp ClosedDate and fire the
     *      resolved notification a second time at whoever reported it.
     *
     * The note is appended to the Description under a timestamped, attributed heading; nothing the
     * payer wrote is overwritten. The timestamp is formatted in GMT rather than through the running
     * user's locale, so the same Case reads identically to everyone who opens it.
     *
     * @param resolutionNote free text. Blank is accepted and recorded as such - refusing to close an
     *                       issue because nobody typed a note would leave issues open for no reason.
     *
     * @return the Case as it now stands, re-queried so Status, IsClosed and ClosedDate reflect the
     *         write the platform actually made.
     */
    public static Case resolveIssue(Id caseId, String resolutionNote) {
        if (caseId == null) {
            throw new PayForceIssueException(CASE_ID_REQUIRED_MESSAGE);
        }

        Case issue = loadCase(caseId);

        if (issue.IsClosed == true) {
            throw new PayForceIssueException(
                fill(ALREADY_CLOSED_TEMPLATE, new List<String>{ String.valueOf(issue.Status) })
            );
        }

        String note = String.isBlank(resolutionNote) ? NO_RESOLUTION_NOTE : resolutionNote.trim();
        String heading =
            '--- Resolution recorded ' +
            System.now().formatGMT('yyyy-MM-dd HH:mm:ss') +
            ' GMT by ' +
            UserInfo.getName() +
            ' ---';

        Case closing = new Case(
            Id = issue.Id,
            Status = closedCaseStatus(),
            Description = appendWithinLimit(issue.Description, '\n\n' + heading + '\n' + note, DESCRIPTION_MAX_LENGTH)
        );

        try {
            Database.update(closing, AccessLevel.USER_MODE);
        } catch (Exception e) {
            System.debug(
                LoggingLevel.ERROR,
                'PayForceIssueService.resolveIssue could not close case ' +
                    caseId +
                    ' - ' +
                    e.getTypeName() +
                    ': ' +
                    e.getMessage()
            );
            throw new PayForceIssueException(RESOLVE_FAILED_MESSAGE);
        }

        // Re-queried rather than trusted: IsClosed is derived from Status by the platform, and an org
        // with a Case trigger or a workflow may have moved the status somewhere else again.
        Case saved = loadCase(caseId);

        PayForceAuditLogger.log(
            AUDIT_EVENT_OTHER,
            saved.Id,
            CASE_OBJECT_API_NAME,
            'GatewayForce issue ' +
                saved.CaseNumber +
                ' resolved. Status: ' +
                String.valueOf(saved.Status) +
                '. Resolution note: ' +
                truncate(note, AUDIT_NOTE_MAX_LENGTH)
        );

        notifyResolved(saved.Id);

        return saved;
    }

    // ================================================================================
    // issuesForPayment
    // ================================================================================

    /**
     * The issues raised against one payment, newest first.
     *
     * Two queries, always: the payment, then the Case it points at. The link is a single lookup, so
     * this returns nought or one row today - see the class header for why the signature is a List.
     *
     * An unknown, deleted or sharing-hidden payment yields an empty list rather than a refusal. This
     * feeds a read-only panel next to a payment; erroring there would turn a stale browser tab into a
     * red toast, and telling the caller that a record they cannot see does exist is worse than
     * telling them nothing.
     */
    public static List<Case> issuesForPayment(Id paymentId) {
        List<Case> issues = new List<Case>();
        if (paymentId == null) {
            return issues;
        }

        try {
            List<Payment__c> payments = [
                SELECT Id, Case__c
                FROM Payment__c
                WHERE Id = :paymentId
                WITH USER_MODE
                LIMIT 1
            ];
            if (payments.isEmpty() || payments[0].Case__c == null) {
                return issues;
            }

            issues = [
                SELECT Id, CaseNumber, Subject, Status, Priority, Description, Origin, SuppliedEmail, IsClosed, CreatedDate, ClosedDate
                FROM Case
                WHERE Id = :payments[0].Case__c
                WITH USER_MODE
                ORDER BY CreatedDate DESC
            ];
        } catch (Exception e) {
            System.debug(
                LoggingLevel.ERROR,
                'PayForceIssueService.issuesForPayment could not load the issues on payment ' +
                    paymentId +
                    ' - ' +
                    e.getTypeName() +
                    ': ' +
                    e.getMessage()
            );
            throw new PayForceIssueException(ISSUE_LIST_FAILED_MESSAGE);
        }

        return issues;
    }

    // ================================================================================
    // RECORD LOADERS
    // ================================================================================

    /** Everything the subject line, the description block and the audit line need, in one query. */
    private static Payment__c loadPayment(Id paymentId) {
        List<Payment__c> found = null;
        try {
            found = [
                SELECT Id, Name, Amount__c, Currency__c, Status__c, Case__c, Merchant__c, Merchant__r.Name
                FROM Payment__c
                WHERE Id = :paymentId
                WITH USER_MODE
                LIMIT 1
            ];
        } catch (Exception e) {
            System.debug(
                LoggingLevel.ERROR,
                'PayForceIssueService could not load payment ' + paymentId + ' - ' + e.getTypeName() + ': ' + e.getMessage()
            );
            throw new PayForceIssueException(PAYMENT_LOAD_FAILED_MESSAGE);
        }

        if (found.isEmpty()) {
            // Deleted, or filtered out by sharing. The same message either way: telling a user which
            // of the two it was tells them a record they cannot see exists.
            throw new PayForceIssueException(PAYMENT_NOT_FOUND_MESSAGE);
        }
        return found[0];
    }

    /** One Case with the full field list, so any caller can build a row from it without a second read. */
    private static Case loadCase(Id caseId) {
        List<Case> found = null;
        try {
            found = [
                SELECT Id, CaseNumber, Subject, Status, Priority, Description, Origin, SuppliedEmail, IsClosed, CreatedDate, ClosedDate
                FROM Case
                WHERE Id = :caseId
                WITH USER_MODE
                LIMIT 1
            ];
        } catch (Exception e) {
            // A malformed or wrong-object Id lands here as well as an FLS failure, which is exactly
            // why the caller gets a sentence instead of a QueryException.
            System.debug(
                LoggingLevel.ERROR,
                'PayForceIssueService could not load case ' + caseId + ' - ' + e.getTypeName() + ': ' + e.getMessage()
            );
            throw new PayForceIssueException(CASE_LOAD_FAILED_MESSAGE);
        }

        if (found.isEmpty()) {
            throw new PayForceIssueException(CASE_NOT_FOUND_MESSAGE);
        }
        return found[0];
    }

    // ================================================================================
    // NOTIFICATIONS
    // ================================================================================

    /**
     * UNIT 6 states that a notification failure must never roll back the business transaction that
     * triggered it. These two wrappers are that rule honoured from the calling side: both run after
     * the Case is committed, and both swallow everything. An issue that was raised but not announced
     * is a support ticket somebody still finds in the queue; an issue that was never raised because
     * an email bounced is a complaint that vanished.
     */
    private static void notifyRaised(Id caseId) {
        try {
            PayForceNotificationService.notifyIssueRaised(caseId);
        } catch (Exception e) {
            System.debug(
                LoggingLevel.WARN,
                'PayForceIssueService raised case ' +
                    caseId +
                    ' but could not notify - ' +
                    e.getTypeName() +
                    ': ' +
                    e.getMessage()
            );
        }
    }

    private static void notifyResolved(Id caseId) {
        try {
            PayForceNotificationService.notifyIssueResolved(caseId);
        } catch (Exception e) {
            System.debug(
                LoggingLevel.WARN,
                'PayForceIssueService resolved case ' +
                    caseId +
                    ' but could not notify - ' +
                    e.getTypeName() +
                    ': ' +
                    e.getMessage()
            );
        }
    }

    // ================================================================================
    // VALUE RESOLUTION
    // ================================================================================

    /** Blank is a refusal here, unlike priority: an issue with no type is not a report of anything. */
    private static String canonicalIssueType(String supplied) {
        if (String.isBlank(supplied)) {
            throw new PayForceIssueException(
                fill(ISSUE_TYPE_REQUIRED_TEMPLATE, new List<String>{ sortedList(ISSUE_TYPES) })
            );
        }
        String trimmed = supplied.trim();
        for (String legal : ISSUE_TYPES) {
            if (legal.equalsIgnoreCase(trimmed)) {
                return legal;
            }
        }
        throw new PayForceIssueException(
            fill(UNKNOWN_ISSUE_TYPE_TEMPLATE, new List<String>{ trimmed, sortedList(ISSUE_TYPES) })
        );
    }

    /** Blank becomes Medium; anything not in the mapping is refused by name. */
    private static String canonicalPriority(String supplied) {
        if (String.isBlank(supplied)) {
            return DEFAULT_PRIORITY;
        }
        String trimmed = supplied.trim();
        for (String legal : PRIORITIES) {
            if (legal.equalsIgnoreCase(trimmed)) {
                return legal;
            }
        }
        throw new PayForceIssueException(
            fill(UNKNOWN_PRIORITY_TEMPLATE, new List<String>{ trimmed, sortedList(PRIORITIES) })
        );
    }

    /**
     * Blank is fine - a signed-in agent raising an issue on a payer's behalf has no address to give.
     * Anything else must look like an email address and must fit the deployed field, because both
     * failures otherwise surface as a platform error message in front of a payer.
     */
    private static String validatedEmail(String supplied) {
        if (String.isBlank(supplied)) {
            return null;
        }
        String trimmed = supplied.trim();
        if (trimmed.length() > SUPPLIED_EMAIL_MAX_LENGTH || !Pattern.matches(EMAIL_PATTERN, trimmed)) {
            throw new PayForceIssueException(fill(INVALID_EMAIL_TEMPLATE, new List<String>{ trimmed }));
        }
        return trimmed;
    }

    /**
     * The Origin value this org can actually accept - see the class header for why this is resolved
     * rather than hardcoded.
     *
     * The describe goes through the compile-time field token `Case.Origin`, never through
     * Schema.getGlobalDescribe(), whose keys carry the GatewayForce prefix in this org. Standard
     * objects and standard fields are never prefixed, but going through the token means the question
     * of the prefix never arises at all.
     *
     * Inactive picklist entries are skipped: an org that deactivated Web rather than deleting it
     * would otherwise get an insert failure from a value the describe still lists.
     */
    @TestVisible
    private static String resolveOrigin() {
        if (originResolved) {
            return cachedOrigin;
        }
        originResolved = true;
        cachedOrigin = null;

        try {
            Boolean fallbackDeployed = false;
            for (Schema.PicklistEntry entry : Case.Origin.getDescribe().getPicklistValues()) {
                if (!entry.isActive()) {
                    continue;
                }
                if (PREFERRED_ORIGIN.equalsIgnoreCase(entry.getValue())) {
                    cachedOrigin = entry.getValue();
                    return cachedOrigin;
                }
                if (FALLBACK_ORIGIN.equalsIgnoreCase(entry.getValue())) {
                    fallbackDeployed = true;
                }
            }
            if (fallbackDeployed) {
                cachedOrigin = FALLBACK_ORIGIN;
            }
        } catch (Exception e) {
            // A describe failure is not a reason to refuse a complaint. Leave Origin unset.
            System.debug(
                LoggingLevel.WARN,
                'PayForceIssueService could not describe Case.Origin - ' + e.getTypeName() + ': ' + e.getMessage()
            );
            cachedOrigin = null;
        }
        return cachedOrigin;
    }

    /**
     * The status this org uses for a closed Case, read from the CaseStatus standard object so a
     * renamed or replaced closed status still closes the issue. `Closed` is preferred when it is one
     * of them, and is the fallback when CaseStatus cannot be read at all.
     */
    @TestVisible
    private static String closedCaseStatus() {
        if (cachedClosedStatus != null) {
            return cachedClosedStatus;
        }
        cachedClosedStatus = CLOSED_STATUS;

        try {
            List<CaseStatus> closedStatuses = [SELECT MasterLabel FROM CaseStatus WHERE IsClosed = TRUE];
            if (!closedStatuses.isEmpty()) {
                String firstClosed = closedStatuses[0].MasterLabel;
                for (CaseStatus status : closedStatuses) {
                    if (CLOSED_STATUS.equalsIgnoreCase(status.MasterLabel)) {
                        firstClosed = status.MasterLabel;
                        break;
                    }
                }
                cachedClosedStatus = firstClosed;
            }
        } catch (Exception e) {
            System.debug(
                LoggingLevel.WARN,
                'PayForceIssueService could not read CaseStatus, falling back to "' +
                    CLOSED_STATUS +
                    '" - ' +
                    e.getTypeName() +
                    ': ' +
                    e.getMessage()
            );
        }
        return cachedClosedStatus;
    }

    // ================================================================================
    // TEXT HELPERS
    // ================================================================================

    /**
     * The Case body: what the reporter said, then the payment reference the contract requires so an
     * agent reading the Case alone knows exactly which payment is being complained about.
     *
     * No gateway token, no card data and no secret goes in here (UNIVERSAL RULE 2) - a Case body is
     * emailed, quoted and forwarded, which is the last place tokenised payment data belongs.
     */
    private static String buildDescription(String description, Payment__c payment, String issueType) {
        String reported = String.isBlank(description) ? NO_DESCRIPTION_GIVEN : description.trim();
        String body =
            reported +
            '\n\n' +
            PAYMENT_REFERENCE_HEADING +
            '\nIssue type: ' +
            issueType +
            '\nPayment: ' +
            String.valueOf(payment.Name) +
            '\nPayment record: ' +
            String.valueOf(payment.Id) +
            '\nAmount: ' +
            formatMoney(payment.Amount__c, payment.Currency__c) +
            '\nPayment status: ' +
            (payment.Status__c == null ? NOT_RECORDED : payment.Status__c) +
            '\nMerchant: ' +
            merchantNameOf(payment);
        return truncate(body, DESCRIPTION_MAX_LENGTH);
    }

    /**
     * Appends without ever losing the newest text. When the two together do not fit, the OLDEST
     * characters are dropped - a resolution note cut in half is a support failure, while a trimmed
     * history is an inconvenience. An addition that alone exceeds the field is itself trimmed, which
     * is the only case where anything new is lost.
     */
    private static String appendWithinLimit(String existing, String addition, Integer maxLength) {
        String tail = (addition == null) ? '' : addition;
        if (tail.length() >= maxLength) {
            return tail.substring(0, maxLength);
        }
        String kept = (existing == null) ? '' : existing;
        Integer room = maxLength - tail.length();
        if (kept.length() > room) {
            kept = kept.substring(kept.length() - room);
        }
        return kept + tail;
    }

    /** The merchant behind the payment, without assuming the parent was queried. */
    private static String merchantNameOf(Payment__c payment) {
        if (payment.Merchant__r == null || String.isBlank(payment.Merchant__r.Name)) {
            return NOT_RECORDED;
        }
        return payment.Merchant__r.Name;
    }

    /**
     * Money as it appears in a Case body or an audit line: the currency code and two decimal places.
     *
     * String.valueOf on a scaled Decimal rather than Decimal.format(), which applies the running
     * user's locale grouping - the same Case would then read "1,250.00" to one agent and "1.250,00"
     * to another, and no test could pin either.
     */
    private static String formatMoney(Decimal amount, String currencyCode) {
        Decimal scaled = (amount == null) ? 0 : amount.setScale(MONEY_SCALE, System.RoundingMode.HALF_UP);
        String rendered = String.valueOf(scaled);
        return String.isBlank(currencyCode) ? rendered : currencyCode.trim() + ' ' + rendered;
    }

    /**
     * Fills {0}, {1}... in a message template, deliberately NOT through String.format.
     *
     * String.format is MessageFormat, which treats a single quote as quoting syntax and an unbalanced
     * brace as a pattern error. Three of these templates echo a value a user typed - an issue type, a
     * priority, an email address - so a payer who types `a{0}b` into the contact box would otherwise
     * turn a refusal into a System.StringException, and the flow would report a system error instead
     * of "that is not a valid email address".
     *
     * Placeholders are filled from the LAST index down to the first, so a substituted value that
     * itself contains something looking like a placeholder is never substituted into again.
     */
    private static String fill(String template, List<String> values) {
        String filled = template;
        for (Integer i = values.size() - 1; i >= 0; i--) {
            filled = filled.replace('{' + i + '}', (values[i] == null) ? '' : values[i]);
        }
        return filled;
    }

    /** A closed list rendered for a refusal message, sorted so the wording is deterministic. */
    private static String sortedList(Set<String> values) {
        List<String> sorted = new List<String>(values);
        sorted.sort();
        return String.join(sorted, ', ');
    }

    private static String truncate(String value, Integer maxLength) {
        if (value == null) {
            return null;
        }
        return (value.length() > maxLength) ? value.substring(0, maxLength) : value;
    }
}