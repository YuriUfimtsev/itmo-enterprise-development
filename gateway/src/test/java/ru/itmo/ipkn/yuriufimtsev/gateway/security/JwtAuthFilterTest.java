package ru.itmo.ipkn.yuriufimtsev.gateway.security;

import io.jsonwebtoken.Jwts;
import io.jsonwebtoken.security.Keys;
import org.junit.jupiter.api.Test;
import org.springframework.mock.web.MockFilterChain;
import org.springframework.mock.web.MockHttpServletRequest;
import org.springframework.mock.web.MockHttpServletResponse;

import java.util.Base64;
import java.util.Date;

import static org.junit.jupiter.api.Assertions.*;

class JwtAuthFilterTest {

    private static final String SECRET = "c2VjcmV0S2V5Rm9ySnd0VG9rZW5HZW5lcmF0aW9uMTIzNDU2Nzg5MA==";
    private static final String OTHER_SECRET = "b3RoZXJTZWNyZXRLZXlGb3JKd3RUb2tlbkdlbmVyYXRpb24xMjM0NQ==";

    private final JwtAuthFilter filter = new JwtAuthFilter(SECRET);
    private final MockHttpServletResponse response = new MockHttpServletResponse();

    private static String token(String secret, long ttlMs) {
        Date now = new Date();
        return Jwts.builder()
                .subject("admin@test.com")
                .issuedAt(now)
                .expiration(new Date(now.getTime() + ttlMs))
                .signWith(Keys.hmacShaKeyFor(Base64.getDecoder().decode(secret)))
                .compact();
    }

    private boolean passes(String path, String authorization) throws Exception {
        MockHttpServletRequest request = new MockHttpServletRequest("GET", path);
        if (authorization != null) {
            request.addHeader("Authorization", authorization);
        }
        MockFilterChain chain = new MockFilterChain();
        filter.doFilter(request, response, chain);
        return chain.getRequest() != null;
    }

    @Test
    void validToken_passesRequest() throws Exception {
        assertTrue(passes("/api/members/1", "Bearer " + token(SECRET, 60_000)));
    }

    @Test
    void missingToken_returns401() throws Exception {
        assertFalse(passes("/api/attendances", null));
        assertEquals(401, response.getStatus());
    }

    @Test
    void tokenSignedWithOtherKey_returns401() throws Exception {
        assertFalse(passes("/api/rate-plans", "Bearer " + token(OTHER_SECRET, 60_000)));
        assertEquals(401, response.getStatus());
    }

    @Test
    void expiredToken_returns401() throws Exception {
        assertFalse(passes("/api/rate-plans", "Bearer " + token(SECRET, -1_000)));
        assertEquals(401, response.getStatus());
    }

    @Test
    void authAndActuatorPaths_doNotRequireToken() throws Exception {
        assertTrue(passes("/api/auth/login", null));
        assertTrue(passes("/actuator/health/readiness", null));
    }
}
