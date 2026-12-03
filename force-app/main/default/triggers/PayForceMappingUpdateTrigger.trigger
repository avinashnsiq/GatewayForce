/**
 * PayForceMappingUpdateTrigger
 * ------------------------------
 * The subscriber for PayForce_Mapping_Update__e. Runs as the Automated Process user, same reason as
 * PayForceSettlementTrigger: the payment that triggered this may have been captured by a Guest User,
 * who can never be granted Edit on whatever object an admin has mapped a payment amount onto.
 */
trigger PayForceMappingUpdateTrigger on PayForce_Mapping_Update__e (after insert) {
    PayForceMappingUpdateHandler.handle(Trigger.new);
}
