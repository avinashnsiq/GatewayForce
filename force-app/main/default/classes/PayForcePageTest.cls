/**
 * PayForcePageTest
 * ----------------
 * Covers PayForcePage, the paging envelope every GatewayForce list controller returns.
 *
 * The class holds no SOQL and no DML, so what is actually worth testing is the arithmetic and the
 * normalisation - and both matter, because hasNext and hasPrevious drive the pager buttons in
 * every list LWC. A wrong hasNext is either a Next button that leads to an empty page or a page
 * of records the user can never reach.
 *
 * The boundaries asserted here:
 *   - first page, middle page, last page;
 *   - a last page that is exactly full, and a last page that is short;
 *   - the one-row-past-a-full-page boundary in both directions;
 *   - a result set that fits on one page;
 *   - an empty result set, including an empty result set asked for at a high page number;
 *   - a page number past the end of the data;
 *   - null and non-positive arguments;
 *   - client-supplied paging values large enough to overflow an Integer multiply.
 *
 * The final test builds real GatewayForce records through PayForceTestDataFactory and pages them the
 * way a controller does, so the envelope is proved against genuine sObject-backed rows and not
 * only against synthetic strings.
 */
@isTest
private class PayForcePageTest {
    /** The fallback PayForcePage applies when it is handed no usable page size. */
    private static final Integer DEFAULT_PAGE_SIZE = 25;

    /** Every member name the contract fixes. A rename here is a breaking change for every list LWC. */
    private static final Set<String> CONTRACT_MEMBERS = new Set<String>{
        'records',
        'totalCount',
        'pageNumber',
        'pageSize',
        'hasNext',
        'hasPrevious'
    };

    /**
     * Builds a List<Object> of placeholder rows. Note the explicit List<Object>: Apex collections
     * are invariant, so a List<String> could not be passed to the constructor's List<Object>
     * parameter. Controllers have to build their row lists the same way.
     */
    private static List<Object> rows(Integer howMany) {
        List<Object> built = new List<Object>();
        for (Integer i = 0; i < howMany; i++) {
            built.add('row-' + i);
        }
        return built;
    }

    // ---------------------------------------------------------------- first, middle, last page

    @isTest
    static void firstPageOfSeveralOffersNextButNotPrevious() {
        PayForcePage page = new PayForcePage(rows(25), 60, 1, 25);

        System.assertEquals(25, page.records.size(), 'records should hold this page only, not the whole result set');
        System.assertEquals(60, page.totalCount, 'totalCount should be the size of the whole result set');
        System.assertEquals(1, page.pageNumber, 'pageNumber should be echoed back unchanged');
        System.assertEquals(25, page.pageSize, 'pageSize should be echoed back unchanged');
        System.assertEquals(true, page.hasNext, '25 of 60 rows are consumed, so a next page exists');
        System.assertEquals(false, page.hasPrevious, 'page 1 has nothing before it');
    }

    @isTest
    static void middlePageOffersBothDirections() {
        PayForcePage page = new PayForcePage(rows(25), 60, 2, 25);

        System.assertEquals(true, page.hasNext, '50 of 60 rows are consumed, so 10 rows remain');
        System.assertEquals(true, page.hasPrevious, 'page 2 has page 1 before it');
    }

    @isTest
    static void lastPageWithAShortFinalPageOffersNoNext() {
        // 60 rows at 25 per page: pages of 25, 25 and 10. Page 3 is the last one.
        PayForcePage page = new PayForcePage(rows(10), 60, 3, 25);

        System.assertEquals(10, page.records.size(), 'the final page should carry the remainder only');
        System.assertEquals(false, page.hasNext, '3 x 25 = 75 reaches past 60, so nothing follows page 3');
        System.assertEquals(true, page.hasPrevious, 'the last page of three has pages before it');
    }

    @isTest
    static void lastPageWhenTheTotalDividesEvenlyOffersNoNext() {
        // The case an off-by-one gets wrong: 50 rows at 25 per page is exactly two full pages, and
        // page 2 must not advertise a third, empty page.
        PayForcePage page = new PayForcePage(rows(25), 50, 2, 25);

        System.assertEquals(false, page.hasNext, '2 x 25 = 50 equals the total, so page 2 is the last page');
        System.assertEquals(true, page.hasPrevious, 'page 2 still has page 1 before it');
    }

    @isTest
    static void theRowAfterAFullPageIsTheOffByOneBoundary() {
        // One row more than two full pages: page 2 must offer a next page, page 3 must not.
        PayForcePage secondOfThree = new PayForcePage(rows(25), 51, 2, 25);
        System.assertEquals(true, secondOfThree.hasNext, 'one row sits beyond 2 x 25, so a third page exists');

        PayForcePage thirdOfThree = new PayForcePage(rows(1), 51, 3, 25);
        System.assertEquals(false, thirdOfThree.hasNext, 'the single trailing row is on page 3, so nothing follows it');
        System.assertEquals(true, thirdOfThree.hasPrevious, 'page 3 has pages before it');
    }

    @isTest
    static void aResultSetThatFitsOnOnePageOffersNeitherDirection() {
        PayForcePage page = new PayForcePage(rows(4), 4, 1, 25);

        System.assertEquals(false, page.hasNext, '4 rows fit inside one page of 25');
        System.assertEquals(false, page.hasPrevious, 'page 1 has nothing before it');
    }

    // ---------------------------------------------------------------- the empty result set

    @isTest
    static void anEmptyResultSetIsASingleEmptyPage() {
        PayForcePage page = new PayForcePage(new List<Object>(), 0, 1, 25);

        System.assertNotEquals(null, page.records, 'records must never be null - the LWC iterates it unconditionally');
        System.assertEquals(0, page.records.size(), 'an empty result set carries no rows');
        System.assertEquals(0, page.totalCount, 'totalCount should be zero');
        System.assertEquals(1, page.pageNumber, 'an empty result set still reports page 1');
        System.assertEquals(false, page.hasNext, 'there is nothing to page forward to');
        System.assertEquals(false, page.hasPrevious, 'there is nothing to page back to');
    }

    @isTest
    static void anEmptyResultSetOffersNoPreviousEvenAtAHighPageNumber() {
        // A filter that wipes out the result set while the user sits on page 7 must not leave a live
        // Previous button pointing at pages that no longer exist.
        PayForcePage page = new PayForcePage(new List<Object>(), 0, 7, 25);

        System.assertEquals(false, page.hasNext, 'an empty result set has no next page');
        System.assertEquals(
            false,
            page.hasPrevious,
            'an empty result set has no previous page either, whatever page number was requested'
        );
    }

    @isTest
    static void nullRecordsBecomeAnEmptyListRatherThanNull() {
        PayForcePage page = new PayForcePage(null, 0, 1, 25);

        System.assertNotEquals(null, page.records, 'a null records argument should be replaced with an empty list');
        System.assertEquals(0, page.records.size(), 'the replacement list should be empty');
    }

    // ---------------------------------------------------------------- defensive normalisation

    @isTest
    static void aNullTotalCountFallsBackToTheSizeOfThePageSupplied() {
        PayForcePage page = new PayForcePage(rows(3), null, 1, 25);

        System.assertEquals(3, page.totalCount, 'a null totalCount should fall back to the size of the page supplied');
        System.assertEquals(false, page.hasNext, 'three rows on a page of 25 is the whole result set');
    }

    @isTest
    static void aNegativeTotalCountIsFlooredAtZero() {
        PayForcePage page = new PayForcePage(rows(0), -12, 1, 25);

        System.assertEquals(0, page.totalCount, 'a negative totalCount is a bug upstream and should be floored at zero');
        System.assertEquals(false, page.hasNext, 'a floored total leaves nothing to page to');
        System.assertEquals(false, page.hasPrevious, 'a floored total leaves nothing to page back to');
    }

    @isTest
    static void nullAndNonPositivePagingArgumentsAreNormalised() {
        PayForcePage nullArgs = new PayForcePage(rows(5), 5, null, null);
        System.assertEquals(1, nullArgs.pageNumber, 'a null pageNumber should become 1');
        System.assertEquals(DEFAULT_PAGE_SIZE, nullArgs.pageSize, 'a null pageSize should become the 25-row default');

        PayForcePage zeroes = new PayForcePage(rows(5), 5, 0, 0);
        System.assertEquals(1, zeroes.pageNumber, 'page 0 does not exist in 1-based paging and should become 1');
        System.assertEquals(DEFAULT_PAGE_SIZE, zeroes.pageSize, 'a page size of 0 should become the 25-row default');

        PayForcePage negatives = new PayForcePage(rows(5), 5, -4, -100);
        System.assertEquals(1, negatives.pageNumber, 'a negative pageNumber should become 1');
        System.assertEquals(DEFAULT_PAGE_SIZE, negatives.pageSize, 'a negative pageSize should become the 25-row default');
        System.assertEquals(false, negatives.hasNext, 'five rows on the default page of 25 is the whole result set');
        System.assertEquals(false, negatives.hasPrevious, 'the normalised page number is 1, which has nothing before it');
    }

    @isTest
    static void aPageNumberPastTheEndOfTheDataStillOffersPrevious() {
        // The stale-bookmark case: the data shrank to 30 rows while the user was on page 9.
        PayForcePage page = new PayForcePage(new List<Object>(), 30, 9, 25);

        System.assertEquals(9, page.pageNumber, 'the requested page number should be reported back honestly');
        System.assertEquals(0, page.records.size(), 'there are no rows that far into a 30-row result set');
        System.assertEquals(false, page.hasNext, 'nothing follows a page that is already past the data');
        System.assertEquals(true, page.hasPrevious, 'rows do exist earlier, so the user can page back to them');
    }

    @isTest
    static void hugePagingArgumentsDoNotOverflowIntoAPhantomNextPage() {
        // 65536 x 32768 is exactly 2^31: as an Integer multiply that wraps to -2147483648, which
        // compares as less than any total and would advertise a next page that cannot exist.
        // PayForcePage widens to Long before multiplying, so the comparison stays truthful.
        PayForcePage page = new PayForcePage(rows(0), 10, 65536, 32768);

        System.assertEquals(
            false,
            page.hasNext,
            'a page far beyond the data must not report a next page, even when the multiply would overflow an Integer'
        );
        System.assertEquals(true, page.hasPrevious, 'ten rows exist earlier in the result set');
    }

    // ---------------------------------------------------------------- the wire contract

    @isTest
    static void everyContractMemberSurvivesSerialisationToTheClient() {
        PayForcePage page = new PayForcePage(rows(2), 5, 1, 2);

        Map<String, Object> wire = (Map<String, Object>) JSON.deserializeUntyped(JSON.serialize(page));

        for (String member : CONTRACT_MEMBERS) {
            System.assert(wire.containsKey(member), 'the serialised page is missing the contract member ' + member);
        }
        System.assertEquals(
            CONTRACT_MEMBERS.size(),
            wire.size(),
            'the serialised page should expose exactly the six contract members, found: ' + wire.keySet()
        );
        System.assertEquals(5, wire.get('totalCount'), 'totalCount should survive serialisation');
        System.assertEquals(true, wire.get('hasNext'), 'hasNext should survive serialisation');
        System.assertEquals(false, wire.get('hasPrevious'), 'hasPrevious should survive serialisation');
    }

    // ---------------------------------------------------------------- against real GatewayForce data

    /**
     * Stands in for the row wrappers the real list controllers build - TransactionRow, RefundRow,
     * SettlementRow. The members are left unannotated here because nothing in this test crosses the
     * Aura boundary; the real wrappers must annotate every member `@AuraEnabled public`, as
     * UNIVERSAL RULE 6 requires, or the LWC receives an empty object.
     */
    private class SampleRow {
        public Id recordId;
        public String name;
        public Decimal amount;
        public String status;

        private SampleRow(Payment__c p) {
            // Direct field access. getPopulatedFieldsAsMap() would hand back GatewayForce-prefixed
            // keys in this org, and a lookup on the bare name would silently return null.
            this.recordId = p.Id;
            this.name = p.Name;
            this.amount = p.Amount__c;
            this.status = p.Status__c;
        }
    }

    @isTest
    static void pagingRealPaymentsProducesACoherentTwoPageResult() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Gateway_Connection__c gc = PayForceTestDataFactory.gateway(m, true);
        PayForceTestDataFactory.capturedPayment(m, gc, 300.00);
        PayForceTestDataFactory.payment(m, gc, 200.00, 'Authorized');
        PayForceTestDataFactory.payment(m, gc, 100.00, 'Failed');

        Integer pageSize = 2;

        Test.startTest();
        Integer totalCount = [SELECT COUNT() FROM Payment__c WHERE Merchant__c = :m.Id];

        List<Object> firstRows = new List<Object>();
        for (Payment__c p : [
            SELECT Id, Name, Amount__c, Status__c
            FROM Payment__c
            WHERE Merchant__c = :m.Id
            ORDER BY Amount__c DESC
            LIMIT 2
            OFFSET 0
        ]) {
            firstRows.add(new SampleRow(p));
        }
        PayForcePage firstPage = new PayForcePage(firstRows, totalCount, 1, pageSize);

        List<Object> secondRows = new List<Object>();
        for (Payment__c p : [
            SELECT Id, Name, Amount__c, Status__c
            FROM Payment__c
            WHERE Merchant__c = :m.Id
            ORDER BY Amount__c DESC
            LIMIT 2
            OFFSET 2
        ]) {
            secondRows.add(new SampleRow(p));
        }
        PayForcePage secondPage = new PayForcePage(secondRows, totalCount, 2, pageSize);
        Test.stopTest();

        System.assertEquals(3, totalCount, 'the factory should have inserted three payments for this merchant');

        System.assertEquals(2, firstPage.records.size(), 'page 1 should carry two of the three payments');
        System.assertEquals(3, firstPage.totalCount, 'totalCount should describe the whole result set, not the page');
        System.assertEquals(true, firstPage.hasNext, 'one payment remains after page 1');
        System.assertEquals(false, firstPage.hasPrevious, 'page 1 has nothing before it');

        System.assertEquals(1, secondPage.records.size(), 'page 2 should carry the single remaining payment');
        System.assertEquals(false, secondPage.hasNext, '2 x 2 = 4 reaches past 3, so page 2 is the last page');
        System.assertEquals(true, secondPage.hasPrevious, 'page 2 has page 1 before it');

        SampleRow highest = (SampleRow) firstPage.records[0];
        System.assertEquals(300.00, highest.amount, 'the largest payment should lead the descending first page');
        System.assertEquals('Captured', highest.status, 'capturedPayment should have written the Captured status');
        System.assertNotEquals(null, highest.name, 'the Payment__c auto-number name should have been carried onto the row');

        SampleRow smallest = (SampleRow) secondPage.records[0];
        System.assertEquals(100.00, smallest.amount, 'the smallest payment should be alone on the final page');
        System.assertEquals('Failed', smallest.status, 'the Failed payment should be the smallest of the three');
    }
}