@IsTest
private class PayForceMappingUpdateSweepSchedulerTest {
    @IsTest
    static void schedulingItQueuesTheBatch() {
        Test.startTest();
        String jobId = System.schedule(
            'PayForce Mapping Update Sweep Test', '0 0 3 * * ?', new PayForceMappingUpdateSweepScheduler()
        );
        Test.stopTest();

        Assert.isNotNull(jobId, 'A scheduled job id means the batch is queued to run.');
    }
}
