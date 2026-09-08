/**
 * payforceOrbit
 * -------------
 * The Orbit: a purely presentational activity indicator shown while a gateway callout is in
 * flight. It talks to no Apex, wires no data, fires no events and owns no state - the parent
 * decides when it is on screen and when it is gone.
 *
 * Public API (exactly the two properties in the build contract):
 *   size  Number  edge length of the ring in pixels, default 52
 *   label String  status text announced and rendered beneath the ring, default 'Awaiting gateway'
 *
 * The visual itself lives in payforceOrbit.css: a conic-gradient running from --pf-muted into
 * --pf-card, masked by a radial-gradient so only the ring survives, spun by
 * `animation: pf-spin 1s linear infinite`. Every colour is read through var() with the
 * Inverted-theme fallback, so the component renders correctly even when no ancestor has set
 * the --pf-* custom properties.
 *
 * Sizing is the one thing CSS cannot know up front, so `size` is handed to the stylesheet as
 * the local custom property --pf-orbit-size on the wrapper element. Ring thickness, and
 * therefore the mask radius, is derived from it in CSS - nothing about the geometry is
 * duplicated here.
 *
 * One styling hook, not an @api property: --pf-orbit-ink. The caption defaults to --pf-ink, the
 * text colour ON THE CARD, which in the Inverted theme is the same value as --pf-ground - so an
 * Orbit placed on the page ground rather than on the card would be invisible. A parent that
 * places it on the ground sets --pf-orbit-ink to var(--pf-card) on the element; custom
 * properties inherit through the shadow boundary, so no property and no markup changes.
 */
import { LightningElement, api } from 'lwc';

/** Contract default: 52px across. */
const DEFAULT_SIZE = 52;

/** Contract default label. */
const DEFAULT_LABEL = 'Awaiting gateway';

/** Below this the masked ring collapses into a smudge, above it the spinner dominates a panel. */
const MIN_SIZE = 12;
const MAX_SIZE = 240;

export default class PayforceOrbit extends LightningElement {
    /**
     * Diameter of the ring in pixels. Accepts a number or a numeric string, because a template
     * that writes size="64" hands over a string. Anything unusable falls back to the default.
     */
    @api size = DEFAULT_SIZE;

    /**
     * Status text. Rendered under the ring and announced by the role="status" live region.
     * Pass an empty string to suppress the caption entirely; leaving it unset keeps the default.
     */
    @api label = DEFAULT_LABEL;

    /**
     * The size actually used, coerced, validated and clamped. Public properties are never
     * mutated in place - the parent owns what it passed in.
     *
     * @returns {number} a finite pixel size between MIN_SIZE and MAX_SIZE
     */
    get resolvedSize() {
        const raw = typeof this.size === 'string' ? Number(this.size.trim()) : this.size;
        if (typeof raw !== 'number' || !Number.isFinite(raw) || raw <= 0) {
            return DEFAULT_SIZE;
        }
        return Math.min(MAX_SIZE, Math.max(MIN_SIZE, Math.round(raw)));
    }

    /**
     * Null and undefined mean "not supplied", so they restore the default. An explicit empty
     * string is a deliberate request for no caption and is honoured as-is.
     *
     * @returns {string} the caption text
     */
    get resolvedLabel() {
        return this.label === null || this.label === undefined ? DEFAULT_LABEL : String(this.label);
    }

    /** @returns {boolean} true when there is caption text worth rendering */
    get hasLabel() {
        return this.resolvedLabel.trim().length > 0;
    }

    /**
     * Feeds the resolved size to the stylesheet as a local custom property. Only geometry
     * travels this way - every colour stays in the stylesheet behind var(--pf-*, fallback).
     *
     * @returns {string} an inline style declaration for the wrapper element
     */
    get orbitStyle() {
        return `--pf-orbit-size: ${this.resolvedSize}px;`;
    }
}