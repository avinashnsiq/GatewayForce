import { LightningElement, api } from 'lwc';

/**
 * payforceInfoTip
 * ----------------
 * A small highlighted "i" button next to a label or field that reveals its explanation in a
 * hover/focus tooltip instead of the text sitting permanently on the page. Pulled out as its own
 * component because the Config Hub puts one of these next to nearly every field now - a single
 * place to fix if the interaction ever needs to change, rather than the same markup copied at
 * every call site.
 *
 * Usage: <c-payforce-info-tip text="Every amount on this merchant is charged in this currency."
 *                              label="About currency"></c-payforce-info-tip>
 * `label` is the accessible name for the trigger button; it defaults to a generic one so callers
 * that only care about the visible tooltip text are not forced to also write an aria label.
 */

let nextId = 0;

export default class PayforceInfoTip extends LightningElement {
    @api text;
    @api label = 'More information';

    tipId = `pf-info-tip-${++nextId}`;
}