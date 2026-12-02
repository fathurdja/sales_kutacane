import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:intl/intl.dart';
import 'package:kasir_kutacane/config/api_config.dart';
import 'package:kasir_kutacane/models/Item.dart';
import 'package:kasir_kutacane/models/transaction.dart';
import 'package:kasir_kutacane/models/user_model.dart';
import 'package:kasir_kutacane/services/auth_service.dart';
import 'package:kasir_kutacane/services/pending_stock_sync_service.dart';
import 'package:kasir_kutacane/services/stock_api_service.dart';
import 'package:kasir_kutacane/services/supabase_sync_service.dart';
import 'package:path_provider/path_provider.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class SyncResult {
  final int total;
  final int success;
  final int failed;
  final List<String> errors;

  SyncResult({
    required this.total,
    required this.success,
    required this.failed,
    required this.errors,
  });

  bool get isAllSuccess => total > 0 && success == total;
}

class OfflineSyncService {
  static const String _queueFileName = 'offline_transactions_queue.json';
  static const String _productsCacheFileName = 'cached_master_products.json';
  static String get _apiUrl => '${ApiConfig.baseUrl}/transaksi';
  static Future<SyncResult>? _inFlightSync;

  /// Membentuk signature item terurut untuk deteksi transaksi duplikat identik
  static String _buildItemsSignature(Transaction trx) {
    final parts = trx.items.map((item) {
      final ty = resolveItemTyunit(item.tyunit, item.name, item.price).toUpperCase();
      return '$ty:${item.quantity}:${item.bonus}:${item.price.round()}';
    }).toList()
      ..sort();
    return parts.join('|');
  }

  static bool _hasConflictingOwners(Transaction a, Transaction b) {
    if (a.userId != null &&
        a.userId! > 0 &&
        b.userId != null &&
        b.userId! > 0 &&
        a.userId != b.userId) {
      return true;
    }

    final nameA = (a.userName ?? '').trim().toLowerCase().replaceAll(' ', '');
    final nameB = (b.userName ?? '').trim().toLowerCase().replaceAll(' ', '');
    if (nameA.isNotEmpty &&
        nameA != 'null' &&
        nameB.isNotEmpty &&
        nameB != 'null' &&
        nameA != nameB) {
      return true;
    }

    return false;
  }

  /// Mendeteksi apakah dua transaksi merupakan nota yang sama:
  /// 1) ID transaksi sama persis (kecuali pemilik berbeda atau konsumen+total jelas berbeda = tabrakan ID offline), ATAU
  /// 2) Fingerprint identik (pemilik tidak bertentangan, konsumen sama, tanggal+jam selisih <= 5 detik, total sama, dan rincian item identik)
  ///    untuk mencegah duplikasi bila server meng-generate ID baru saat sync ulang dari Supabase/HP.
  static bool isSameTransaction(Transaction a, Transaction b) {
    final idA = a.id_transaksi.trim();
    final idB = b.id_transaksi.trim();
    final conflictingOwners = _hasConflictingOwners(a, b);

    if (idA.isNotEmpty && idA == idB) {
      if (conflictingOwners) return false;
      final custA = a.customerName.trim().toLowerCase();
      final custB = b.customerName.trim().toLowerCase();
      final bothCustDifferent =
          custA.isNotEmpty && custB.isNotEmpty && custA != custB;
      final totalDifferent = (a.total - b.total).abs() >= 1.0;
      if (bothCustDifferent && totalDifferent) return false;
      return true;
    }

    if (conflictingOwners) return false;

    final custA = a.customerName.trim().toLowerCase();
    final custB = b.customerName.trim().toLowerCase();
    if (custA.isEmpty || custA != custB) return false;

    if ((a.total - b.total).abs() >= 1.0) return false;

    final diffSeconds = a.date.difference(b.date).inSeconds.abs();
    if (diffSeconds > 5) return false;

    return _buildItemsSignature(a) == _buildItemsSignature(b);
  }

  /// Memfilter transaksi untuk tampilan berdasarkan akun yang login.
  /// Admin dapat melihat semua; Sales hanya melihat miliknya sendiri.
  static List<Transaction> filterTransactionsForUser(
    List<Transaction> transactions,
    UserModel? user, {
    bool currentUserOnly = true,
  }) {
    if (!currentUserOnly || user == null) return transactions;
    if (user.isUserAdmin) return transactions;
    return transactions
        .where((trx) => AuthService.doesTransactionBelongToUser(trx, user))
        .toList();
  }

  /// Memfilter transaksi yang BOLEH disinkronkan (POST ke server) menggunakan token `user`.
  /// Demi mencegah transaksi Sales 2 di-POST memakai token Sales 1 / Admin (yang menyebabkan
  /// server mencatat user_id pengirim), tiap user hanya menyinkronkan nota miliknya sendiri.
  static List<Transaction> filterTransactionsForSync(
    List<Transaction> transactions,
    UserModel? user, {
    bool allowUnattributedLocal = false,
  }) {
    if (user == null) return transactions;
    return transactions.where((trx) {
      if (AuthService.doesTransactionBelongToUser(trx, user)) return true;
      if (allowUnattributedLocal &&
          (trx.userId == null || trx.userId! <= 0) &&
          (trx.userName == null || trx.userName!.trim().isEmpty)) {
        return true;
      }
      return false;
    }).toList();
  }

  /// Mendapatkan file direktori dokumen lokal aplikasi
  static Future<File> _getLocalFile(String fileName) async {
    final directory = await getApplicationDocumentsDirectory();
    final filePath = '${directory.path}/$fileName';
    return File(filePath);
  }

  // ========================================================
  // 1. RESOLVER TYUNIT CERDAS
  // ========================================================

  /// Meresolve kode tyunit yang valid berdasarkan tyunit, nama produk, dan harga
  static String resolveItemTyunit(
    String? currentTyunit,
    String itemName,
    double price, [
    List<Item>? productsList,
  ]) {
    final cur = currentTyunit?.trim().toUpperCase();
    if (cur != null && cur.isNotEmpty && cur != 'BV01') {
      return cur;
    }

    final cleanName = itemName.trim().toLowerCase();

    // Jika kode BV01 dan namanya memang galon, cek harga apakah spesifik varian tertentu
    if (cur == 'BV01' && (cleanName.contains('galon') || cleanName.isEmpty)) {
      if (price == 13000) return 'BV02';
      if (price == 16000) return 'BV03';
      if (price == 17000) return 'BV04';
      if (price == 75000) return 'BV06';
      if (price == 85000) return 'BV07';
      return 'BV01';
    }

    // Cocokkan dari daftar master produk jika ada
    if (productsList != null && productsList.isNotEmpty) {
      final exactMatch = productsList.where(
        (p) =>
            p.name.trim().toLowerCase() == cleanName &&
            (p.price - price).abs() < 1,
      ).firstOrNull;
      if (exactMatch != null && exactMatch.tyunit.isNotEmpty) {
        return exactMatch.tyunit;
      }

      final nameMatch = productsList.where(
        (p) => p.name.trim().toLowerCase() == cleanName,
      ).firstOrNull;
      if (nameMatch != null && nameMatch.tyunit.isNotEmpty) {
        return nameMatch.tyunit;
      }
    }

    // Fallback berdasarkan aturan komoditas resmi Boneva
    if (cleanName.contains('galon') || cleanName.contains('gln')) {
      if (price == 13000) return 'BV02';
      if (price == 16000) return 'BV03';
      if (price == 17000) return 'BV04';
      if (price == 75000) return 'BV06';
      if (price == 85000) return 'BV07';
      return 'BV01';
    } else if (cleanName.contains('600')) {
      if (price == 37000) return 'BV09';
      if (price == 38000) return 'BV10';
      if (price == 38500) return 'BV11';
      if (price == 39000) return 'BV12';
      if (price == 40000) return 'BV13';
      return 'BV08';
    } else if (cleanName.contains('1500') ||
        cleanName.contains('1.5') ||
        cleanName.contains('1,5')) {
      if (price == 41000) return 'BV15';
      if (price == 42000) return 'BV16';
      if (price == 43000) return 'BV17';
      return 'BV14';
    } else if (cleanName.contains('gelas') ||
        cleanName.contains('gls') ||
        cleanName.contains('cup')) {
      if (price == 21000) return 'BV19';
      if (price == 21500) return 'BV22';
      if (price == 22000) return 'BV20';
      if (price == 22500) return 'BV23';
      if (price == 23000) return 'BV21';
      return 'BV18';
    }

    return cur ?? 'BV01';
  }

  // ========================================================
  // 2. MANAJEMEN ANTREAN TRANSAKSI OFFLINE
  // ========================================================

  /// Menyimpan transaksi ke penyimpanan lokal smartphone
  static Future<void> saveOfflineTransaction(
    Transaction transaction, {
    bool savedToSupabase = false,
  }) async {
    try {
      final file = await _getLocalFile(_queueFileName);
      List<dynamic> queue = [];

      if (await file.exists()) {
        final content = await file.readAsString();
        if (content.trim().isNotEmpty) {
          queue = jsonDecode(content);
        }
      }

      // Hindari duplikasi hanya untuk transaksi milik user yang sama (atau fingerprint identik)
      // Jangan hapus jika id_transaksi tabrakan antar sales yang berbeda.
      queue.removeWhere((item) {
        try {
          final existingTrx = Transaction.fromJson(item as Map<String, dynamic>);
          return isSameTransaction(existingTrx, transaction);
        } catch (_) {
          return false;
        }
      });

      final dateFormat = DateFormat('yyyy-MM-dd HH:mm:ss');
      final transactionJson = {
        'id': transaction.id.isNotEmpty ? transaction.id : transaction.id_transaksi,
        'id_transaksi': transaction.id_transaksi,
        'customerName': transaction.customerName,
        'customer_name': transaction.customerName,
        'alamat': transaction.alamat,
        'date': dateFormat.format(transaction.date),
        'tanggal': transaction.date.toIso8601String(),
        'total': transaction.total,
        'status': transaction.status,
        'is_offline': true,
        'saved_to_supabase': savedToSupabase,
        'saved_at': DateTime.now().toIso8601String(),
        'user_id': transaction.userId ?? AuthService.currentUser?.id,
        'user_name': transaction.userName ?? AuthService.currentUser?.name,
        'tanggal_pelunasan': transaction.tanggalPelunasan != null
            ? DateFormat('yyyy-MM-dd').format(transaction.tanggalPelunasan!)
            : null,
        'items': transaction.items.map((item) {
          final price = item.price.truncateToDouble() == item.price
              ? item.price.toInt()
              : item.price;
          final subtotal = item.subtotal.truncateToDouble() == item.subtotal
              ? item.subtotal.toInt()
              : item.subtotal;
          final tyunit = resolveItemTyunit(item.tyunit, item.name, item.price);
          return {
            'tyunit': tyunit,
            'name': item.nameController.text,
            'nama_barang': item.nameController.text,
            'price': price,
            'harga': price,
            'quantity': item.quantity > 0 ? item.quantity : 1,
            'bonus': item.bonus,
            'subtotal': subtotal,
          };
        }).toList(),
      };

      queue.add(transactionJson);
      await file.writeAsString(jsonEncode(queue));
      debugPrint('Berhasil simpan offline: ${transaction.id_transaksi}');
    } catch (e) {
      debugPrint('Gagal simpan offline ke file lokal: $e');
      rethrow;
    }
  }

  /// Menghasilkan ID transaksi berikutnya (format Trx-YYYYMMDD-NNNN) yang aman
  /// dari tabrakan ID antar sales saat offline/failover.
  static String generateNextTransactionId(
    DateTime date,
    Iterable<String> existingIds,
  ) {
    final datePart = DateFormat('yyyyMMdd').format(date);
    final prefix = 'Trx-$datePart-';
    int maxCounter = 0;
    for (final rawId in existingIds) {
      final idStr = rawId.trim();
      if (idStr.startsWith(prefix)) {
        final suffix = idStr.replaceFirst(prefix, '');
        final numVal = int.tryParse(suffix) ?? 0;
        if (numVal > maxCounter) maxCounter = numVal;
      }
    }
    return '$prefix${(maxCounter + 1).toString().padLeft(4, '0')}';
  }

  /// Membaca daftar transaksi offline yang belum tersinkronkan.
  /// Jika [currentUserOnly] = true dan akun login adalah Sales (bukan Admin),
  /// hanya mengembalikan transaksi milik Sales yang sedang login.
  static Future<List<Transaction>> getPendingTransactions({
    bool currentUserOnly = false,
    UserModel? filterUser,
  }) async {
    try {
      final file = await _getLocalFile(_queueFileName);
      if (!await file.exists()) return [];

      final content = await file.readAsString();
      if (content.trim().isEmpty) return [];

      final List<dynamic> data = jsonDecode(content);
      final parsed = data
          .map<Transaction>(
            (json) => Transaction.fromJson(json as Map<String, dynamic>),
          )
          .toList();

      if (filterUser != null) {
        return filterTransactionsForUser(
          parsed,
          filterUser,
          currentUserOnly: true,
        );
      }
      if (currentUserOnly) {
        return filterTransactionsForUser(
          parsed,
          AuthService.currentUser,
          currentUserOnly: true,
        );
      }
      return parsed;
    } catch (e) {
      debugPrint('Gagal membaca antrean offline: $e');
      return [];
    }
  }

  /// Menghitung jumlah nota offline milik user aktif yang belum tersinkronkan
  static Future<int> getPendingCount({bool currentUserOnly = true}) async {
    final pending = await getPendingTransactions(
      currentUserOnly: currentUserOnly,
    );
    return pending.length;
  }

  /// Menghapus nota tertentu dari antrean offline (misal setelah sukses sync)
  static Future<void> removePendingTransaction(
    String idTransaksi, {
    int? ownerUserId,
    String? ownerUserName,
  }) async {
    try {
      final file = await _getLocalFile(_queueFileName);
      if (!await file.exists()) return;

      final content = await file.readAsString();
      if (content.trim().isEmpty) return;

      List<dynamic> queue = jsonDecode(content);
      queue.removeWhere((item) {
        if (item['id_transaksi'] != idTransaksi) return false;
        if (ownerUserId != null ||
            (ownerUserName != null && ownerUserName.trim().isNotEmpty)) {
          try {
            final trx = Transaction.fromJson(item as Map<String, dynamic>);
            if (ownerUserId != null &&
                trx.userId != null &&
                trx.userId! > 0 &&
                trx.userId != ownerUserId) {
              return false;
            }
            if (ownerUserName != null &&
                ownerUserName.trim().isNotEmpty &&
                (trx.userName ?? '').trim().isNotEmpty &&
                trx.userName!.trim().toLowerCase() !=
                    ownerUserName.trim().toLowerCase()) {
              return false;
            }
          } catch (_) {}
        }
        return true;
      });
      await file.writeAsString(jsonEncode(queue));
    } catch (e) {
      debugPrint('Gagal menghapus item antrean offline: $e');
    }
  }

  /// Menghapus seluruh antrean offline
  static Future<void> clearQueue() async {
    try {
      final file = await _getLocalFile(_queueFileName);
      if (await file.exists()) {
        await file.writeAsString(jsonEncode([]));
      }
    } catch (e) {
      debugPrint('Gagal membersihkan antrean: $e');
    }
  }

  // ========================================================
  // 3. SINKRONISASI KE SERVER UTAMA (LARAVEL API)
  // ========================================================

  /// Menyinkronkan seluruh transaksi offline ke server saat online (Single-Flight & Anti-Duplikasi)
  static Future<SyncResult> syncPendingTransactions() {
    if (_inFlightSync != null) {
      return _inFlightSync!;
    }
    final future = _executeSyncPendingTransactions();
    _inFlightSync = future;
    future.whenComplete(() {
      if (identical(_inFlightSync, future)) {
        _inFlightSync = null;
      }
    });
    return future;
  }

  static Future<bool> checkSameTransactionOnServerById(
    Transaction targetTrx,
    String searchId,
    Map<String, String> authHeaders,
  ) async {
    for (final reqHeaders in [
      authHeaders,
      const {'Accept': 'application/json'},
    ]) {
      try {
        final searchRes = await http
            .get(
              Uri.parse('$_apiUrl?search=${Uri.encodeQueryComponent(searchId)}'),
              headers: reqHeaders,
            )
            .timeout(const Duration(seconds: 4));
        if (searchRes.statusCode == 200) {
          final dynamic decoded = jsonDecode(searchRes.body);
          if (decoded is List) {
            final searched = decoded
                .map<Transaction>((j) => Transaction.fromJson(j as Map<String, dynamic>))
                .toList();
            if (searched.any((srv) => isSameTransaction(targetTrx, srv))) {
              return true;
            }
          }
        }
      } catch (_) {}
    }
    return false;
  }

  static Future<String> resolveCollisionFreeTransactionId(
    DateTime date,
    String fallbackId,
    List<Transaction> serverTransactions,
  ) async {
    final prefix = 'Trx-${DateFormat('yyyyMMdd').format(date)}-';
    final Set<String> usedIds = serverTransactions
        .map((t) => t.id_transaksi.trim())
        .where((id) => id.startsWith(prefix))
        .toSet();
    try {
      final searchRes = await http
          .get(
            Uri.parse('$_apiUrl?search=${Uri.encodeQueryComponent(prefix)}'),
            headers: const {'Accept': 'application/json'},
          )
          .timeout(const Duration(seconds: 4));
      if (searchRes.statusCode == 200) {
        final dynamic decoded = jsonDecode(searchRes.body);
        if (decoded is List) {
          for (final item in decoded) {
            final idStr = (item['id_transaksi'] ?? '').toString().trim();
            if (idStr.startsWith(prefix)) usedIds.add(idStr);
          }
        }
      }
    } catch (_) {}
    if (usedIds.isEmpty) usedIds.add(fallbackId);
    return generateNextTransactionId(date, usedIds);
  }

  static Future<SyncResult> _executeSyncPendingTransactions() async {
    final currentUser = AuthService.currentUser;
    final allPending = await getPendingTransactions();
    // Isolasi per user: hanya sinkronkan nota lokal milik user yang sedang login
    // agar bearer token pengirim selalu sesuai pemilik transaksi aslinya.
    final pendingList = filterTransactionsForSync(
      allPending,
      currentUser,
      allowUnattributedLocal: true,
    );
    if (pendingList.isEmpty) {
      // Tetap cek buffer Supabase & stok offline meski antrean HP untuk user ini kosong
      try {
        await SupabaseSyncService.syncSupabaseTransactionsToServer();
      } catch (_) {}
      try {
        await PendingStockSyncService.syncPendingStockEntries();
      } catch (_) {}
      return SyncResult(total: 0, success: 0, failed: 0, errors: []);
    }

    int successCount = 0;
    int failedCount = 0;
    List<String> errors = [];

    final headers = await AuthService.getAuthHeaders();

    // Ambil daftar transaksi server terbaru satu kali untuk deteksi duplikat (ID maupun Fingerprint)
    List<Transaction> serverTransactions = [];
    bool fetchedServerList = false;
    try {
      final listRes = await http
          .get(Uri.parse(_apiUrl), headers: headers)
          .timeout(const Duration(seconds: 8));
      if (listRes.statusCode == 200) {
        final dynamic decoded = jsonDecode(listRes.body);
        if (decoded is List) {
          serverTransactions = decoded
              .map<Transaction>((j) => Transaction.fromJson(j as Map<String, dynamic>))
              .toList();
          fetchedServerList = true;
        }
      }
    } catch (e) {
      debugPrint('Pra-cek transaksi server gagal ($e), akan dilanjutkan per item.');
    }

    // Muat cache produk lokal untuk membantu resolving tyunit & mencocokkan stok
    final cachedProducts = await getCachedProducts();

    for (final trx in pendingList) {
      try {
        // 1. Cek apakah nota identik (pemilik cocok + ID sama ATAU fingerprint sama) sudah ada di server
        bool alreadyOnServer = fetchedServerList &&
            serverTransactions.any((srv) => isSameTransaction(trx, srv));

        if (!alreadyOnServer) {
          alreadyOnServer = await checkSameTransactionOnServerById(
            trx,
            trx.id_transaksi,
            headers,
          );
        }

        if (alreadyOnServer) {
          // Sudah ada di server -> langsung bersihkan dari antrean HP & buffer Supabase milik user ini
          await removePendingTransaction(
            trx.id_transaksi,
            ownerUserId: trx.userId,
            ownerUserName: trx.userName,
          );
          successCount++;
          try {
            final supabase = Supabase.instance.client;
            final sbRow = await supabase
                .from('transaksi')
                .select('id_transaksi, sales_name')
                .eq('id_transaksi', trx.id_transaksi)
                .maybeSingle();
            final canDeleteSb = sbRow != null &&
                (currentUser == null ||
                    AuthService.doesMapBelongToUser(
                      Map<String, dynamic>.from(sbRow),
                      currentUser,
                    ));
            if (canDeleteSb) {
              await supabase
                  .from('transaksi_items')
                  .delete()
                  .eq('id_transaksi', trx.id_transaksi);
              await supabase
                  .from('transaksi')
                  .delete()
                  .eq('id_transaksi', trx.id_transaksi);
            }
          } catch (_) {}
          debugPrint('Anti-Duplikasi: ${trx.id_transaksi} sudah ada di server (ID/Fingerprint cocok), dilewati.');
          continue;
        }

        // Jika ID bentrok dengan nota milik sales lain yang sudah ada di server, buat ID baru sebelum POST
        String postId = trx.id_transaksi;
        if (serverTransactions.any((srv) => srv.id_transaksi.trim() == postId.trim())) {
          postId = await resolveCollisionFreeTransactionId(
            trx.date,
            postId,
            serverTransactions,
          );
          debugPrint('Tabrakan ID terdeteksi (${trx.id_transaksi}), dialihkan ke $postId');
        }

        final formattedDate =
            DateFormat('yyyy-MM-dd HH:mm:ss').format(trx.date);

        Map<String, dynamic> buildPayload(String useId) => {
          'id_transaksi': useId,
          'customerName': trx.customerName,
          'customer_name': trx.customerName,
          'alamat': trx.alamat,
          'date': formattedDate,
          'tanggal': formattedDate,
          'user_id': trx.userId ?? AuthService.currentUser?.id,
          'user_name': trx.userName ?? AuthService.currentUser?.name,
          'total': trx.total.truncateToDouble() == trx.total
              ? trx.total.toInt()
              : trx.total,
          'status': trx.status,
          if (trx.tanggalPelunasan != null || trx.status == 'LUNAS')
            'tanggal_pelunasan': trx.tanggalPelunasan != null
                ? DateFormat('yyyy-MM-dd').format(trx.tanggalPelunasan!)
                : DateFormat('yyyy-MM-dd').format(trx.date),
          'items': trx.items.map((item) {
            final tyunit = resolveItemTyunit(
              item.tyunit,
              item.name,
              item.price,
              cachedProducts,
            );
            final price = item.price.truncateToDouble() == item.price
                ? item.price.toInt()
                : item.price;
            final subtotal = item.subtotal.truncateToDouble() == item.subtotal
                ? item.subtotal.toInt()
                : item.subtotal;
            final qty = item.quantity > 0 ? item.quantity : 1;
            return {
              'tyunit': tyunit,
              'name': item.name,
              'nama_barang': item.name,
              'price': price,
              'harga': price,
              'quantity': qty,
              'bonus': item.bonus,
              'subtotal': subtotal,
            };
          }).toList(),
        };

        var response = await http
            .post(
              Uri.parse(_apiUrl),
              headers: headers,
              body: jsonEncode(buildPayload(postId)),
            )
            .timeout(const Duration(seconds: 12));

        var resBody = response.body;
        var isDuplicate = response.statusCode == 409 ||
            resBody.contains('Duplicate entry') ||
            resBody.contains('1062') ||
            resBody.toLowerCase().contains('already exists');

        if (isDuplicate) {
          // Pastikan apakah benar transaksi kita yang sudah tersimpan ATAU ID terpakai nota sales lain
          final sameExists = await checkSameTransactionOnServerById(
            trx,
            postId,
            headers,
          );
          if (!sameExists) {
            postId = await resolveCollisionFreeTransactionId(
              trx.date,
              postId,
              serverTransactions,
            );
            debugPrint('Retry POST dengan ID baru akibat tabrakan ID antar sales: $postId');
            response = await http
                .post(
                  Uri.parse(_apiUrl),
                  headers: headers,
                  body: jsonEncode(buildPayload(postId)),
                )
                .timeout(const Duration(seconds: 12));
            resBody = response.body;
            isDuplicate = response.statusCode == 409 ||
                resBody.contains('Duplicate entry') ||
                resBody.contains('1062') ||
                resBody.toLowerCase().contains('already exists');
          }
        }

        if (response.statusCode == 200 || response.statusCode == 201 || isDuplicate) {
          // Berhasil dikirim ke server atau sudah pernah tercatat -> hapus dari antrean offline milik user ini
          await removePendingTransaction(
            trx.id_transaksi,
            ownerUserId: trx.userId,
            ownerUserName: trx.userName,
          );
          final syncedTrx = Transaction(
            id: postId,
            id_transaksi: postId,
            customerName: trx.customerName,
            date: trx.date,
            alamat: trx.alamat,
            items: trx.items,
            total: trx.total,
            status: trx.status,
            tanggalPelunasan: trx.tanggalPelunasan,
            userId: trx.userId,
            userName: trx.userName,
          );
          serverTransactions.add(syncedTrx);
          fetchedServerList = true;
          successCount++;

          // Bersihkan buffer Supabase HANYA jika row di Supabase milik user ini (jangan hapus milik sales lain bila ID tabrakan)
          try {
            final supabase = Supabase.instance.client;
            final sbRow = await supabase
                .from('transaksi')
                .select('id_transaksi, sales_name')
                .eq('id_transaksi', trx.id_transaksi)
                .maybeSingle();
            final canDeleteSb = sbRow != null &&
                (currentUser == null ||
                    AuthService.doesMapBelongToUser(
                      Map<String, dynamic>.from(sbRow),
                      currentUser,
                    ));
            if (canDeleteSb) {
              await supabase
                  .from('transaksi_items')
                  .delete()
                  .eq('id_transaksi', trx.id_transaksi);
              await supabase
                  .from('transaksi')
                  .delete()
                  .eq('id_transaksi', trx.id_transaksi);
              debugPrint('Buffer Supabase untuk ${trx.id_transaksi} berhasil dibersihkan.');
            }
          } catch (e) {
            debugPrint('Catatan: Gagal membersihkan buffer Supabase: $e');
          }
        } else {
          failedCount++;
          String msg = 'Gagal sync ${trx.id_transaksi} (${response.statusCode})';
          try {
            final errBody = jsonDecode(resBody);
            if (errBody is Map && errBody.containsKey('message')) {
              msg = '${trx.id_transaksi}: ${errBody['message']}';
            }
          } catch (_) {}
          errors.add(msg);
        }
      } catch (e) {
        failedCount++;
        errors.add('${trx.id_transaksi}: $e');
      }
    }

    // Sinkronkan juga transaksi cadangan di buffer Supabase ke server utama
    // dan bersihkan buffer setelah cocok, tanpa menghapus stok di munit
    try {
      await SupabaseSyncService.syncSupabaseTransactionsToServer();
    } catch (e) {
      debugPrint('Sync Supabase transactions error: $e');
    }

    // Sinkronkan antrean perubahan stok offline (TAMBAH_PASOKAN & SET_STOK_AWAL) ke server utama
    try {
      await PendingStockSyncService.syncPendingStockEntries();
    } catch (e) {
      debugPrint('Sync pending stock entries error: $e');
    }

    // Jika ada yang berhasil disinkronkan, update data stok & rekonsiliasi dari server
    if (successCount > 0) {
      try {
        StockApiService.invalidateCache();
        final latestProducts = await StockApiService.fetchProducts();
        if (latestProducts.isNotEmpty) {
          await cacheProducts(latestProducts);
          debugPrint('Stok berhasil dicocokkan ulang setelah sinkronisasi $successCount nota.');
        }
      } catch (e) {
        debugPrint('Gagal refresh stock setelah sync (tetap mempertahankan stok lokal): $e');
      }
    }

    return SyncResult(
      total: pendingList.length,
      success: successCount,
      failed: failedCount,
      errors: errors,
    );
  }

  // ========================================================
  // 4. CACHE PRODUK LOKAL (Agar kasir tetap bisa pilih produk & cocok stok)
  // ========================================================

  /// Menyimpan cache master stock lokal agar kasir tetap bisa memilih barang saat offline
  static Future<void> cacheProducts(List<Item> products) async {
    try {
      if (products.isEmpty) return;
      final file = await _getLocalFile(_productsCacheFileName);
      final jsonList = products.map((p) => p.toJson()).toList();
      await file.writeAsString(jsonEncode(jsonList));
    } catch (e) {
      debugPrint('Gagal cache produk lokal: $e');
    }
  }

  /// Memperbarui satu produk di cache lokal (misalnya saat edit master produk ke 0)
  static Future<void> updateCachedProduct(
    String tyunit,
    String newName,
    double newPrice,
  ) async {
    try {
      final cached = await getCachedProducts();
      final updated = cached.map((p) {
        if (p.tyunit.toUpperCase() == tyunit.toUpperCase()) {
          return Item(
            tyunit: p.tyunit,
            name: newName,
            price: newPrice,
            stock: p.stock,
            kelompok: p.kelompok,
            kuota: p.kuota,
            terjual: p.terjual,
            sisaKuota: p.sisaKuota,
          );
        }
        return p;
      }).toList();
      await cacheProducts(updated);
    } catch (e) {
      debugPrint('Error updating cached product: $e');
    }
  }

  /// Memperbarui kuota dan sisa stok seluruh produk dalam satu kelompok di cache lokal HP
  static Future<void> updateCachedGroupStock(
    String kelompok,
    int newStockAwal,
    int newSisaStock, {
    bool resetTerjual = false,
  }) async {
    try {
      final cached = await getCachedProducts();
      final updated = cached.map((p) {
        if (p.kelompok.toUpperCase() == kelompok.toUpperCase()) {
          final terjual = resetTerjual ? 0 : p.terjual;
          return Item(
            tyunit: p.tyunit,
            name: p.name,
            price: p.price,
            stock: newSisaStock,
            kelompok: p.kelompok,
            kuota: newStockAwal,
            terjual: terjual,
            sisaKuota: newSisaStock,
          );
        }
        return p;
      }).toList();
      await cacheProducts(updated);
      debugPrint('Berhasil update cache lokal stok kelompok $kelompok (awal=$newStockAwal, sisa=$newSisaStock).');
    } catch (e) {
      debugPrint('Error updateCachedGroupStock: $e');
    }
  }

  /// Mengambil daftar produk dari cache lokal jika server sedang offline
  static Future<List<Item>> getCachedProducts() async {
    try {
      final file = await _getLocalFile(_productsCacheFileName);
      if (!await file.exists()) return _getDefaultProductsFallback();

      final content = await file.readAsString();
      if (content.trim().isEmpty) return _getDefaultProductsFallback();

      final List<dynamic> data = jsonDecode(content);
      return data
          .map<Item>((json) => Item.fromJson(json as Map<String, dynamic>))
          .toList();
    } catch (e) {
      debugPrint('Gagal baca cache produk lokal, pakai fallback: $e');
      return _getDefaultProductsFallback();
    }
  }

  /// Data bawaan 23 produk Boneva lengkap jika aplikasi benar-benar pertama kali dibuka tanpa internet
  static List<Item> _getDefaultProductsFallback() {
    return [
      Item(tyunit: 'BV01', name: 'Boneva Galon isi saja', price: 0, stock: 18, kelompok: 'GALON', kuota: 429, terjual: 0, sisaKuota: 18),
      Item(tyunit: 'BV02', name: 'Boneva Galon isi saja', price: 13000, stock: 18, kelompok: 'GALON', kuota: 429, terjual: 186, sisaKuota: 18),
      Item(tyunit: 'BV03', name: 'Boneva Galon isi saja', price: 16000, stock: 18, kelompok: 'GALON', kuota: 429, terjual: 199, sisaKuota: 18),
      Item(tyunit: 'BV04', name: 'Boneva Galon isi saja', price: 17000, stock: 18, kelompok: 'GALON', kuota: 429, terjual: 24, sisaKuota: 18),
      Item(tyunit: 'BV05', name: 'Boneva Galon + isi', price: 0, stock: 18, kelompok: 'GALON', kuota: 429, terjual: 0, sisaKuota: 18),
      Item(tyunit: 'BV06', name: 'Boneva Galon + isi', price: 75000, stock: 18, kelompok: 'GALON', kuota: 429, terjual: 0, sisaKuota: 18),
      Item(tyunit: 'BV07', name: 'Boneva Galon + isi', price: 85000, stock: 18, kelompok: 'GALON', kuota: 429, terjual: 2, sisaKuota: 18),
      Item(tyunit: 'BV08', name: 'Boneva Botol 600 Ml', price: 0, stock: 28, kelompok: 'BOTOL_600', kuota: 405, terjual: 0, sisaKuota: 28),
      Item(tyunit: 'BV09', name: 'Boneva Botol 600 Ml', price: 37000, stock: 28, kelompok: 'BOTOL_600', kuota: 405, terjual: 30, sisaKuota: 28),
      Item(tyunit: 'BV10', name: 'Boneva Botol 600 Ml', price: 38000, stock: 28, kelompok: 'BOTOL_600', kuota: 405, terjual: 30, sisaKuota: 28),
      Item(tyunit: 'BV11', name: 'Boneva Botol 600 Ml', price: 38500, stock: 28, kelompok: 'BOTOL_600', kuota: 405, terjual: 0, sisaKuota: 28),
      Item(tyunit: 'BV12', name: 'Boneva Botol 600 Ml', price: 39000, stock: 28, kelompok: 'BOTOL_600', kuota: 405, terjual: 20, sisaKuota: 28),
      Item(tyunit: 'BV13', name: 'Boneva Botol 600 Ml', price: 40000, stock: 28, kelompok: 'BOTOL_600', kuota: 405, terjual: 297, sisaKuota: 28),
      Item(tyunit: 'BV14', name: 'Boneva Botol 1,5 L', price: 0, stock: 52, kelompok: 'BOTOL_1500', kuota: 84, terjual: 0, sisaKuota: 52),
      Item(tyunit: 'BV15', name: 'Boneva Botol 1,5 L', price: 41000, stock: 52, kelompok: 'BOTOL_1500', kuota: 84, terjual: 0, sisaKuota: 52),
      Item(tyunit: 'BV16', name: 'Boneva Botol 1,5 L', price: 42000, stock: 52, kelompok: 'BOTOL_1500', kuota: 84, terjual: 12, sisaKuota: 52),
      Item(tyunit: 'BV17', name: 'Boneva Botol 1,5 L', price: 43000, stock: 52, kelompok: 'BOTOL_1500', kuota: 84, terjual: 20, sisaKuota: 52),
      Item(tyunit: 'BV18', name: 'Boneva Gelas', price: 0, stock: 53, kelompok: 'GELAS', kuota: 529, terjual: 0, sisaKuota: 53),
      Item(tyunit: 'BV19', name: 'Boneva Gelas', price: 21000, stock: 53, kelompok: 'GELAS', kuota: 529, terjual: 25, sisaKuota: 53),
      Item(tyunit: 'BV20', name: 'Boneva Gelas', price: 22000, stock: 53, kelompok: 'GELAS', kuota: 529, terjual: 328, sisaKuota: 53),
      Item(tyunit: 'BV21', name: 'Boneva Gelas', price: 23000, stock: 53, kelompok: 'GELAS', kuota: 529, terjual: 123, sisaKuota: 53),
      Item(tyunit: 'BV22', name: 'Boneva Gelas', price: 21500, stock: 53, kelompok: 'GELAS', kuota: 529, terjual: 0, sisaKuota: 53),
      Item(tyunit: 'BV23', name: 'Boneva Gelas', price: 22500, stock: 53, kelompok: 'GELAS', kuota: 529, terjual: 0, sisaKuota: 53),
    ];
  }
}
