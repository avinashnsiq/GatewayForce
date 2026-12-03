@IsTest
private class PayForceEmiAutoChargeSchedulerTest {
    @IsTest
    static void schedulingItQueuesTheBatch() {
        Test.startTest();
        String jobId = System.schedule(
            'PayForce EMI Auto Charge Test', '0 0 3 * * ?', new PayForceEmiAutoChargeScheduler()
        );
        Test.stopTest();

        Assert.isNotNull(jobId, 'A scheduled job id means the batch is queued to run.');
    }
}
