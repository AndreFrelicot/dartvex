import 'dart:convert';

import 'package:dartvex_auth_better/dartvex_auth_better.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

const _user = '{"id":"user-1","email":"user@example.com","name":"User"}';

/// Requests seen by [_revokingClient], as `METHOD path [Authorization]`.
typedef _Log = List<String>;

/// A client whose `/change-password` answers [changeResponse] and whose
/// `/convex/token` answers [convexTokenResponse] (a JWT by default).
BetterAuthClient _revokingClient(
  _Log log, {
  required http.Response Function() changeResponse,
  http.Response Function()? convexTokenResponse,
}) {
  return BetterAuthClient(
    baseUrl: 'https://example.convex.site',
    httpClient: MockClient((request) async {
      log.add(
        '${request.method} ${request.url.path} '
        '${request.headers['Authorization']}',
      );
      switch (request.url.path) {
        case '/api/auth/change-password':
          return changeResponse();
        case '/api/auth/convex/token':
          return convexTokenResponse?.call() ??
              http.Response('{"token":"convex-jwt"}', 200);
        case '/api/auth/sign-out':
          return http.Response('{"success":true}', 200);
      }
      return http.Response('not found', 404);
    }),
  );
}

void main() {
  group('BetterAuthClient.changePassword', () {
    for (final baseUrl in [
      'https://example.convex.cloud',
      'https://example.convex.site/',
    ]) {
      test(
        'uses session bearer authentication and keeps sessions ($baseUrl)',
        () async {
          final client = BetterAuthClient(
            baseUrl: baseUrl,
            httpClient: MockClient((request) async {
              expect(
                request.url.toString(),
                'https://example.convex.site/api/auth/change-password',
              );
              expect(request.method, 'POST');
              expect(request.headers['Authorization'], 'Bearer session-token');
              expect(request.headers['Content-Type'], 'application/json');
              expect(jsonDecode(request.body), {
                'currentPassword': 'OldPass123',
                'newPassword': 'NewPass123',
                'revokeOtherSessions': false,
              });
              return http.Response('{"token":null,"user":$_user}', 200);
            }),
          );
          expect(
            await client.changePassword(
              sessionToken: 'session-token',
              currentPassword: 'OldPass123',
              newPassword: 'NewPass123',
            ),
            isNull,
          );
        },
      );
    }

    test('returns the replacement session when revoking sessions', () async {
      final log = <String>[];
      final client = _revokingClient(
        log,
        changeResponse: () =>
            http.Response('{"token":"replacement-token","user":$_user}', 200),
      );
      final session = await client.changePassword(
        sessionToken: 'session-token',
        currentPassword: 'OldPass123',
        newPassword: 'NewPass123',
        revokeOtherSessions: true,
      );
      expect(session, isNotNull);
      expect(session!.sessionToken, 'replacement-token');
      expect(session.token, 'convex-jwt');
      expect(session.userId, 'user-1');
      expect(session.email, 'user@example.com');
      expect(session.name, 'User');
      expect(log, [
        'POST /api/auth/change-password Bearer session-token',
        'GET /api/auth/convex/token Bearer replacement-token',
      ]);
    });

    test('sends revokeOtherSessions: true', () async {
      final client = BetterAuthClient(
        baseUrl: 'https://example.convex.site',
        httpClient: MockClient((request) async {
          if (request.url.path == '/api/auth/convex/token') {
            return http.Response('{"token":"convex-jwt"}', 200);
          }
          expect(
            (jsonDecode(request.body) as Map)['revokeOtherSessions'],
            true,
          );
          return http.Response(
            '{"token":"replacement-token","user":$_user}',
            200,
          );
        }),
      );
      await client.changePassword(
        sessionToken: 'session-token',
        currentPassword: 'OldPass123',
        newPassword: 'NewPass123',
        revokeOtherSessions: true,
      );
    });

    test('prefers the replacement bearer token header', () async {
      final log = <String>[];
      final client = _revokingClient(
        log,
        changeResponse: () => http.Response(
          '{"token":"replacement-token","user":$_user}',
          200,
          headers: {'set-auth-token': 'signed-replacement-token'},
        ),
      );
      final session = await client.changePassword(
        sessionToken: 'session-token',
        currentPassword: 'OldPass123',
        newPassword: 'NewPass123',
        revokeOtherSessions: true,
      );
      expect(session!.sessionToken, 'signed-replacement-token');
      expect(
        log.last,
        'GET /api/auth/convex/token Bearer signed-replacement-token',
      );
    });

    test('uses the Convex JWT cookie without fetching a token', () async {
      final log = <String>[];
      final client = _revokingClient(
        log,
        changeResponse: () => http.Response(
          '{"token":"replacement-token","user":$_user}',
          200,
          headers: {
            'set-cookie': 'better-auth.convex_jwt=cookie-jwt; Path=/; HttpOnly',
          },
        ),
      );
      final session = await client.changePassword(
        sessionToken: 'session-token',
        currentPassword: 'OldPass123',
        newPassword: 'NewPass123',
        revokeOtherSessions: true,
      );
      expect(session!.token, 'cookie-jwt');
      expect(log, hasLength(1));
    });

    for (final (label, response) in [
      ('rejects', () => http.Response('{"message":"Unauthorized"}', 401)),
      ('fails on', () => http.Response('unavailable', 503)),
    ]) {
      test(
        'signs out the replacement session when /convex/token $label it',
        () async {
          final log = <String>[];
          final client = _revokingClient(
            log,
            changeResponse: () => http.Response(
              '{"token":"replacement-token","user":$_user}',
              200,
            ),
            convexTokenResponse: response,
          );
          await expectLater(
            client.changePassword(
              sessionToken: 'session-token',
              currentPassword: 'OldPass123',
              newPassword: 'NewPass123',
              revokeOtherSessions: true,
            ),
            throwsA(
              isA<BetterAuthException>()
                  .having((e) => e.retryable, 'retryable', isFalse)
                  .having(
                    (e) => e.message,
                    'message',
                    allOf(
                      contains('changed the password'),
                      contains('sign in again with the new password'),
                    ),
                  ),
            ),
          );
          await Future<void>.delayed(Duration.zero);
          expect(
            log.last,
            'POST /api/auth/sign-out Bearer replacement-token',
          );
        },
      );
    }

    for (final status in [200, 400, 401]) {
      test('surfaces Better Auth errors with status $status', () async {
        final client = BetterAuthClient(
          baseUrl: 'https://example.convex.site',
          httpClient: MockClient(
            (_) async => http.Response(
              '{"code":"INVALID_PASSWORD","message":"Invalid password"}',
              status,
            ),
          ),
        );
        await expectLater(
          client.changePassword(
            sessionToken: 'session-token',
            currentPassword: 'wrong',
            newPassword: 'NewPass123',
          ),
          throwsA(
            isA<BetterAuthException>()
                .having(
                    (e) => e.message, 'message', contains('Invalid password'))
                .having((e) => e.code, 'code', 'INVALID_PASSWORD')
                .having((e) => e.retryable, 'retryable', isFalse),
          ),
        );
      });
    }

    for (final status in [429, 503]) {
      test('marks status $status as retryable', () async {
        final client = BetterAuthClient(
          baseUrl: 'https://example.convex.site',
          httpClient: MockClient(
            (_) async => http.Response('{"message":"Try later"}', status),
          ),
        );
        await expectLater(
          client.changePassword(
            sessionToken: 'session-token',
            currentPassword: 'OldPass123',
            newPassword: 'NewPass123',
          ),
          throwsA(
            isA<BetterAuthException>()
                .having((e) => e.retryable, 'retryable', isTrue),
          ),
        );
      });
    }

    for (final body in ['<html>Server error</html>', '[]']) {
      test('rejects malformed successful responses: $body', () async {
        final client = BetterAuthClient(
          baseUrl: 'https://example.convex.site',
          httpClient: MockClient((_) async => http.Response(body, 200)),
        );
        await expectLater(
          client.changePassword(
            sessionToken: 'session-token',
            currentPassword: 'OldPass123',
            newPassword: 'NewPass123',
          ),
          throwsA(isA<BetterAuthException>()),
        );
      });
    }

    test(
      'rejects revocation responses missing the replacement token',
      () async {
        final log = <String>[];
        final client = _revokingClient(
          log,
          changeResponse: () =>
              http.Response('{"token":null,"user":$_user}', 200),
        );
        await expectLater(
          client.changePassword(
            sessionToken: 'session-token',
            currentPassword: 'OldPass123',
            newPassword: 'NewPass123',
            revokeOtherSessions: true,
          ),
          throwsA(
            isA<BetterAuthException>()
                .having((e) => e.retryable, 'retryable', isFalse)
                .having(
                  (e) => e.message,
                  'message',
                  contains('did not return a replacement session token'),
                ),
          ),
        );
        expect(log, hasLength(1));
      },
    );

    test('keeps passwords out of error messages', () async {
      final client = BetterAuthClient(
        baseUrl: 'https://example.convex.site',
        httpClient: MockClient(
          (_) async => http.Response('{"message":"Invalid password"}', 400),
        ),
      );
      try {
        await client.changePassword(
          sessionToken: 'session-token',
          currentPassword: 'OldSecret!',
          newPassword: 'NewSecret!',
        );
        fail('expected a BetterAuthException');
      } on BetterAuthException catch (error) {
        final text = '$error ${error.message} ${error.data}';
        expect(text, isNot(contains('OldSecret!')));
        expect(text, isNot(contains('NewSecret!')));
        expect(text, isNot(contains('session-token')));
      }
    });
  });
}
