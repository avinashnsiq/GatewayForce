/**
 * PayForceGatewayMock
 * -------------------
 * HttpCalloutMock used by every GatewayForce callout test.
 *
 *   Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, '{"approved":true}'));
 *
 * Constructed with the HTTP status code to return and the response body to return. A null status
 * code becomes 200 and a null body becomes an empty string, so a test can never accidentally
 * hand back a null response.
 *
 * The mock also records the request it was handed. Tests use that to prove the negative that
 * matters most on this platform: that no card number, CVV or gateway secret ever reaches the
 * wire, and that only the opaque payment method token is transmitted.
 */
@isTest
public class PayForceGatewayMock implements HttpCalloutMock {
    private static final Integer DEFAULT_STATUS_CODE = 200;

    private static final Map<Integer, String> STATUS_TEXT_BY_CODE = new Map<Integer, String>{
        200 => 'OK',
        201 => 'Created',
        202 => 'Accepted',
        204 => 'No Content',
        400 => 'Bad Request',
        401 => 'Unauthorized',
        402 => 'Payment Required',
        403 => 'Forbidden',
        404 => 'Not Found',
        409 => 'Conflict',
        422 => 'Unprocessable Entity',
        429 => 'Too Many Requests',
        500 => 'Internal Server Error',
        502 => 'Bad Gateway',
        503 => 'Service Unavailable',
        504 => 'Gateway Timeout'
    };

    private final Integer statusCode;
    private final String body;

    /** The most recent request this mock answered. Null until the first callout. */
    public HttpRequest lastRequest { get; private set; }

    /** How many times this mock has been asked to respond. */
    public Integer callCount { get; private set; }

    public PayForceGatewayMock(Integer statusCode, String body) {
        this.statusCode = (statusCode == null) ? DEFAULT_STATUS_CODE : statusCode;
        this.body = (body == null) ? '' : body;
        this.callCount = 0;
    }

    public HttpResponse respond(HttpRequest request) {
        this.lastRequest = request;
        this.callCount = this.callCount + 1;

        HttpResponse response = new HttpResponse();
        response.setStatusCode(this.statusCode);
        response.setStatus(statusTextFor(this.statusCode));
        response.setHeader('Content-Type', 'application/json');
        response.setBody(this.body);
        return response;
    }

    /** Body of the most recent request, or an empty string when nothing has been sent yet. */
    public String lastRequestBody() {
        if (this.lastRequest == null || this.lastRequest.getBody() == null) {
            return '';
        }
        return this.lastRequest.getBody();
    }

    private static String statusTextFor(Integer code) {
        if (STATUS_TEXT_BY_CODE.containsKey(code)) {
            return STATUS_TEXT_BY_CODE.get(code);
        }
        return (code >= 200 && code < 300) ? 'OK' : 'Error';
    }
}