/**
 * PayForceColour
 * --------------
 * Which ink reads on a given surface.
 *
 * WHY THIS EXISTS
 *   The checkout theme used to alias ink to the page background - buildTheme did
 *   `theme.put(THEME_KEY_INK, ground)` and the portal design tokens did the same. That only held
 *   together while the card was dark: a light page and a dark card happen to contrast, so one
 *   value could do both jobs. The moment the shipped palette became a white page on a white card,
 *   ink was white on white and the whole checkout rendered as an empty box - the text was all
 *   there in the DOM and none of it was visible.
 *
 *   Ink is not a colour someone picks. It is a function of the surface it sits on, and that is
 *   what this class computes. A merchant choosing any background at all can no longer produce a
 *   page their customer cannot read.
 *
 * THE MATHS
 *   Relative luminance exactly as WCAG 2.1 defines it, then a threshold. Not a simple average of
 *   the channels: the eye is far more sensitive to green than to blue, and an average calls
 *   #0000FF light when it is not.
 */
public with sharing class PayForceColour {
    /** Near-black rather than pure black: pure black on white is harsher than it needs to be. */
    private static final String DARK_INK = '#16171A';
    private static final String LIGHT_INK = '#FFFFFF';

    /*
     * Above this relative luminance a surface takes dark ink.
     *
     * 0.45 rather than the midpoint 0.5, because #16171A on a mid-grey scores better than white
     * does, so the tipping point sits below halfway.
     */
    private static final Double LIGHT_THRESHOLD = 0.45;

    /* Green dominates because the eye does. These are WCAG's coefficients, not a guess. */
    private static final Double R_WEIGHT = 0.2126;
    private static final Double G_WEIGHT = 0.7152;
    private static final Double B_WEIGHT = 0.0722;

    private static final String HEX_DIGITS = '0123456789abcdef';

    /**
     * The text colour that reads on `surfaceHex`.
     *
     * @param surfaceHex  the surface the text will sit on, as #RGB or #RRGGBB
     * @return near-black on a light surface, white on a dark one. Near-black for anything
     *         unparseable, because a white default is what caused the blank page in the first place.
     */
    public static String inkOn(String surfaceHex) {
        Integer[] rgb = toRgb(surfaceHex);
        if (rgb == null) {
            return DARK_INK;
        }
        Double luminance =
            R_WEIGHT * channel(rgb[0]) + G_WEIGHT * channel(rgb[1]) + B_WEIGHT * channel(rgb[2]);
        return luminance > LIGHT_THRESHOLD ? DARK_INK : LIGHT_INK;
    }

    /** @return the three channels 0-255, or null when the string is not a hex colour. */
    @TestVisible
    private static Integer[] toRgb(String hex) {
        if (String.isBlank(hex)) {
            return null;
        }
        String value = hex.trim().toLowerCase().removeStart('#');
        // #abc is the same colour as #aabbcc, and both are valid CSS.
        if (value.length() == 3) {
            value =
                value.substring(0, 1) + value.substring(0, 1) +
                value.substring(1, 2) + value.substring(1, 2) +
                value.substring(2, 3) + value.substring(2, 3);
        }
        if (value.length() != 6) {
            return null;
        }
        Integer[] out = new List<Integer>{ 0, 0, 0 };
        for (Integer i = 0; i < 3; i++) {
            Integer high = HEX_DIGITS.indexOf(value.substring(i * 2, i * 2 + 1));
            Integer low = HEX_DIGITS.indexOf(value.substring(i * 2 + 1, i * 2 + 2));
            if (high < 0 || low < 0) {
                return null;
            }
            out[i] = high * 16 + low;
        }
        return out;
    }

    /*
     * The WCAG curve's own constants, held as Double.
     *
     * A bare decimal literal in Apex is a Decimal, and Double arithmetic against one yields a
     * Decimal that Math.pow will not accept. Naming them is cheaper than casting at every use.
     */
    private static final Double LINEAR_CUTOFF = 0.03928;
    private static final Double LINEAR_DIVISOR = 12.92;
    private static final Double GAMMA_OFFSET = 0.055;
    private static final Double GAMMA_SCALE = 1.055;
    private static final Double GAMMA = 2.4;

    /** One channel, linearised. The WCAG curve, not a straight 0-1 scale. */
    private static Double channel(Integer raw) {
        Double v = Double.valueOf(raw) / 255.0;
        if (v <= LINEAR_CUTOFF) {
            return v / LINEAR_DIVISOR;
        }
        Double base = (v + GAMMA_OFFSET) / GAMMA_SCALE;
        return Math.pow(base, GAMMA);
    }
}