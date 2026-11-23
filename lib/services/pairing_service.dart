import 'dart:math';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';
import '../models/pair_invite.dart';
import '../models/pairing.dart';
import '../models/user.dart';

class PairingService extends ChangeNotifier {
  final SupabaseClient _supabase;
  Pairing? _currentPairing;
  AppUser? _partner;
  bool _isLoading = false;
  String? _errorMessage;
  RealtimeChannel? _pairingChannel;

  PairingService(this._supabase);

  static const alreadyPairedError =
      "You're already paired. Unpair first to pair with someone else.";
  static const inviterPairedError =
      "That code's owner is already paired with someone else.";

  Pairing? get currentPairing => _currentPairing;
  AppUser? get partner => _partner;
  bool get isLoading => _isLoading;
  String? get errorMessage => _errorMessage;
  bool get isPaired => _currentPairing?.isActive ?? false;

  Future<List<AppUser>> getPastPartners(String userId) async {
    try {
      // Get all past cancelled pairings
      final pairingsResponse = await _supabase
          .from('pairings')
          .select()
          .or('requester_id.eq.$userId,recipient_id.eq.$userId')
          .eq('status', PairingStatus.cancelled.name)
          .order('updated_at', ascending: false)
          .limit(10);

      final List<AppUser> pastPartners = [];
      final Set<String> seenPartnerIds = {};

      for (final pairingJson in pairingsResponse as List) {
        final pairing = Pairing.fromJson(pairingJson);
        final partnerId = pairing.requesterId == userId
            ? pairing.recipientId
            : pairing.requesterId;

        if (partnerId != null && !seenPartnerIds.contains(partnerId)) {
          seenPartnerIds.add(partnerId);

          try {
            final userResponse = await _supabase
                .from('users')
                .select()
                .eq('id', partnerId)
                .single();

            pastPartners.add(AppUser.fromJson(userResponse));
          } catch (e) {
            if (kDebugMode) print('Error loading past partner: $e');
          }
        }
      }

      return pastPartners;
    } catch (e) {
      if (kDebugMode) print('Error getting past partners: $e');
      return [];
    }
  }

  Future<bool> repairWithUser(String userId, String partnerId) async {
    _setLoading(true);
    _clearError();

    try {
      // Cancel any existing pending pairings
      await _supabase
          .from('pairings')
          .update({'status': PairingStatus.cancelled.name})
          .eq('requester_id', userId)
          .eq('status', PairingStatus.pending.name);

      // Create new pairing directly as active
      final pairingCode = _generatePairingCode();
      final pairingId = const Uuid().v4();

      final pairingData = {
        'id': pairingId,
        'requester_id': userId,
        'recipient_id': partnerId,
        'pairing_code': pairingCode,
        'status': PairingStatus.active.name,
        'created_at': DateTime.now().toUtc().toIso8601String(),
        'accepted_at': DateTime.now().toUtc().toIso8601String(),
      };

      await _supabase.from('pairings').insert(pairingData);
      await checkPairingStatus(userId);

      _setLoading(false);
      return true;
    } catch (e) {
      _setError('Failed to re-pair. Please try again.');
      if (kDebugMode) print('Re-pair error: $e');
      _setLoading(false);
      return false;
    }
  }

  Future<void> checkPairingStatus(String userId) async {
    _setLoading(true);
    _clearError();

    try {
      // Check if user has an active pairing (get all and take the most recent)
      final response = await _supabase
          .from('pairings')
          .select()
          .or('requester_id.eq.$userId,recipient_id.eq.$userId')
          .eq('status', PairingStatus.active.name)
          .order('accepted_at', ascending: false)
          .limit(1);

      if ((response as List).isNotEmpty) {
        _currentPairing = Pairing.fromJson(response.first);
        await _loadPartner(userId);
      } else {
        // Ensure no stale data
        _currentPairing = null;
        _partner = null;
      }

      _setLoading(false);
      _setupRealtimeSubscription(userId);
    } on SocketException {
      _setError('No internet connection. Please check your network.');
      _setLoading(false);
    } on PostgrestException catch (e) {
      _setError('Failed to check pairing status: ${e.message}');
      _setLoading(false);
    } catch (e) {
      _setError('Failed to check pairing status. Please try again.');
      if (kDebugMode) print('Check pairing error: $e');
      _setLoading(false);
    }
  }

  Future<void> _loadPartner(String userId) async {
    try {
      if (_currentPairing == null) return;

      final partnerId = _currentPairing!.requesterId == userId
          ? _currentPairing!.recipientId
          : _currentPairing!.requesterId;

      if (partnerId == null) return;

      final response =
          await _supabase.from('users').select().eq('id', partnerId).single();

      _partner = AppUser.fromJson(response);
      notifyListeners();
    } catch (e) {
      if (kDebugMode) {
        print('Error loading partner: $e');
      }
    }
  }

  void _setupRealtimeSubscription(String userId) {
    _pairingChannel?.unsubscribe();

    _pairingChannel = _supabase
        .channel('pairings:$userId')
        .onPostgresChanges(
          event: PostgresChangeEvent.all,
          schema: 'public',
          table: 'pairings',
          callback: (payload) {
            _handleRealtimeUpdate(payload, userId);
          },
        )
        .subscribe();
  }

  void _handleRealtimeUpdate(PostgresChangePayload payload, String userId) {
    final eventType = payload.eventType;
    final newRecord = payload.newRecord;

    if (eventType == PostgresChangeEvent.update ||
        eventType == PostgresChangeEvent.insert) {
      final pairing = Pairing.fromJson(newRecord);
      if (pairing.isActive) {
        _currentPairing = pairing;
        _loadPartner(userId);
      }
    } else if (eventType == PostgresChangeEvent.delete) {
      _currentPairing = null;
      _partner = null;
      notifyListeners();
    }
  }

  String _generatePairingCode() {
    const chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';
    final random = Random();
    return List.generate(
      8,
      (index) => chars[random.nextInt(chars.length)],
    ).join();
  }

  Future<String?> getMyPendingPairingCode(String userId) async {
    try {
      final response = await _supabase
          .from('pairings')
          .select('pairing_code')
          .eq('requester_id', userId)
          .eq('status', PairingStatus.pending.name)
          .maybeSingle();

      if (response != null && response['pairing_code'] != null) {
        return response['pairing_code'] as String;
      }
      return null;
    } catch (e) {
      if (kDebugMode) print('Error getting pending pairing code: $e');
      return null;
    }
  }

  Future<String?> createPairingCode(String userId) async {
    _setLoading(true);
    _clearError();

    try {
      // Cancel any existing pending pairing requests by this user
      await _supabase
          .from('pairings')
          .update({'status': PairingStatus.cancelled.name})
          .eq('requester_id', userId)
          .eq('status', PairingStatus.pending.name);

      final pairingCode = _generatePairingCode();
      final pairingId = const Uuid().v4();

      final pairingData = {
        'id': pairingId,
        'requester_id': userId,
        'pairing_code': pairingCode,
        'status': PairingStatus.pending.name,
        'created_at': DateTime.now().toUtc().toIso8601String(),
      };

      await _supabase.from('pairings').insert(pairingData);

      // Update user's pairing code
      await _supabase
          .from('users')
          .update({'pairing_code': pairingCode}).eq('id', userId);

      _setLoading(false);
      return pairingCode;
    } on SocketException {
      _setError('No internet connection. Cannot create pairing code.');
      _setLoading(false);
      return null;
    } on PostgrestException catch (e) {
      _setError('Failed to create pairing code: ${e.message}');
      if (kDebugMode) print('PostgrestException: ${e.message}');
      if (kDebugMode) print('Details: ${e.details}');
      _setLoading(false);
      return null;
    } catch (e) {
      _setError('Failed to create pairing code. Please try again.');
      if (kDebugMode) print('Create pairing code error: $e');
      _setLoading(false);
      return null;
    }
  }

  Future<bool> acceptPairingCode(String userId, String pairingCode) async {
    _setLoading(true);
    _clearError();

    try {
      if (kDebugMode) print('Accepting pairing code: $pairingCode');

      // The joiner can't update a pending row under RLS (recipient_id is
      // still NULL), so the join runs server-side in accept_pairing.
      try {
        await _supabase.rpc('accept_pairing', params: {
          'p_code': pairingCode.trim().toUpperCase(),
          'p_user_id': userId,
        });
      } on PostgrestException catch (e) {
        if (e.message.contains('invalid_code')) {
          _setError('Invalid or expired pairing code');
          _setLoading(false);
          return false;
        }
        if (e.message.contains('own_code')) {
          _setError('Cannot pair with yourself');
          _setLoading(false);
          return false;
        }
        if (e.message.contains('already_paired')) {
          _setError(alreadyPairedError);
          _setLoading(false);
          return false;
        }
        if (e.message.contains('inviter_paired')) {
          _setError(inviterPairedError);
          _setLoading(false);
          return false;
        }
        rethrow;
      }

      if (kDebugMode) print('Pairing updated successfully');

      // Load updated pairing status
      await checkPairingStatus(userId);

      _setLoading(false);
      return true;
    } on SocketException {
      _setError('No internet connection. Cannot accept pairing.');
      _setLoading(false);
      return false;
    } on PostgrestException catch (e) {
      _setError('Failed to accept pairing: ${e.message}');
      if (kDebugMode) print('PostgrestException: ${e.message}');
      if (kDebugMode) print('Details: ${e.details}');
      _setLoading(false);
      return false;
    } catch (e) {
      _setError('Failed to accept pairing. Please try again.');
      if (kDebugMode) print('Accept pairing error: $e');
      _setLoading(false);
      return false;
    }
  }

  // --- Invite links ---------------------------------------------------------

  /// The inviter's first name for an invite [code] ('' if they have none),
  /// or null when the code isn't valid or the request fails.
  Future<String?> invitePreview(String code) async {
    try {
      final name =
          await _supabase.rpc('pair_invite_preview', params: {'p_code': code});
      return name is String ? name : null;
    } catch (e) {
      if (kDebugMode) print('Invite preview error: $e');
      return null;
    }
  }

  /// Records a `pair_invite_sent` usage event. Never throws.
  Future<void> logInviteSent(String channel) async {
    try {
      await _supabase
          .rpc('log_pair_invite_sent', params: {'p_channel': channel});
    } catch (e) {
      if (kDebugMode) print('Invite sent logging error: $e');
    }
  }

  /// If the user opened a partner's invite link before signing in, pairs
  /// them now. Returns null when there was nothing to do, or when it
  /// couldn't tell (offline), in which case the code is kept for next launch.
  Future<PairInviteOutcome?> claimPendingInvite(String userId) async {
    final code = await PairInvite.pending();
    if (code == null) return null;

    await checkPairingStatus(userId);
    if (errorMessage != null) return null;

    if (isPaired) {
      await PairInvite.clear();
      return const PairInviteOutcome(
        paired: false,
        message: "You're already paired, so the invite link wasn't used.",
      );
    }

    if (await acceptPairingCode(userId, code)) {
      await PairInvite.clear();
      final name = partner?.displayName?.trim();
      return PairInviteOutcome(
        paired: true,
        message: (name == null || name.isEmpty)
            ? "You're paired! Tasks you share now show up for both of you."
            : "You're paired with $name! Tasks you share now show up for "
                'both of you.',
      );
    }

    final error = errorMessage ?? '';
    if (error == 'Cannot pair with yourself') {
      await PairInvite.clear();
      return const PairInviteOutcome(
        paired: false,
        message: "That's your own invite link. Send it to your partner.",
      );
    }
    if (error == alreadyPairedError) {
      // Paired between the status check and the join (another device?).
      await PairInvite.clear();
      return const PairInviteOutcome(
        paired: false,
        message: "You're already paired, so the invite link wasn't used.",
      );
    }
    if (error == inviterPairedError) {
      await PairInvite.clear();
      return const PairInviteOutcome(
        paired: false,
        message: 'Whoever sent that invite has paired with someone else.',
      );
    }
    if (error == 'Invalid or expired pairing code') {
      await PairInvite.clear();
      return const PairInviteOutcome(
        paired: false,
        message: 'That invite link has expired. Ask for a new one.',
      );
    }
    if (error.startsWith('Failed to accept pairing:')) {
      // The server refused for some other reason; retrying won't help.
      await PairInvite.clear();
      return const PairInviteOutcome(
        paired: false,
        message: "Couldn't pair from that invite link. Ask for a new one.",
      );
    }
    return null; // Probably offline: keep the code and try next launch.
  }

  Future<bool> unpair(String userId) async {
    _setLoading(true);
    _clearError();

    try {
      // Find ALL active pairings for this user (should only be one, but handle edge cases)
      final activePairings = await _supabase
          .from('pairings')
          .select()
          .or('requester_id.eq.$userId,recipient_id.eq.$userId')
          .eq('status', PairingStatus.active.name);

      if (activePairings.isEmpty) {
        _setError('No active pairing to remove');
        _setLoading(false);
        return false;
      }

      // Cancel all active pairings
      for (final pairingData in activePairings as List) {
        final pairing = Pairing.fromJson(pairingData);
        await _supabase.from('pairings').update({
          'status': PairingStatus.cancelled.name,
          'updated_at': DateTime.now().toUtc().toIso8601String(),
        }).eq('id', pairing.id);

        // The database clears both users' paired_with_* columns when the
        // pairing ends (trigger clear_pairing_state_on_end); clients can't
        // write them, and couldn't write the partner's row anyway.
      }

      _currentPairing = null;
      _partner = null;
      _setLoading(false);
      notifyListeners();
      return true;
    } on SocketException {
      _setError('No internet connection. Cannot unpair.');
      _setLoading(false);
      return false;
    } on PostgrestException catch (e) {
      _setError('Failed to unpair: ${e.message}');
      _setLoading(false);
      return false;
    } catch (e) {
      _setError('Failed to unpair. Please try again.');
      if (kDebugMode) print('Unpair error: $e');
      _setLoading(false);
      return false;
    }
  }

  Future<List<Pairing>> getPairingHistory(String userId) async {
    try {
      final response = await _supabase
          .from('pairings')
          .select()
          .or('requester_id.eq.$userId,recipient_id.eq.$userId')
          .order('created_at', ascending: false);

      return (response as List).map((json) => Pairing.fromJson(json)).toList();
    } catch (e) {
      if (kDebugMode) {
        print('Error loading pairing history: $e');
      }
      return [];
    }
  }

  void _setLoading(bool value) {
    _isLoading = value;
    notifyListeners();
  }

  void _setError(String message) {
    _errorMessage = message;
    notifyListeners();
  }

  void _clearError() {
    _errorMessage = null;
  }

  void clearError() {
    _clearError();
    notifyListeners();
  }

  @override
  void dispose() {
    _pairingChannel?.unsubscribe();
    super.dispose();
  }
}
