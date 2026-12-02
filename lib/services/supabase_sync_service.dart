import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:intl/intl.dart';
import 'package:kasir_kutacane/config/api_config.dart';
import 'package:kasir_kutacane/models/Item.dart';
import 'package:kasir_kutacane/models/stock_group.dart';
import 'package:kasir_kutacane/models/transaction.dart';
import 'package:kasir_kutacane/models/transactionItem.dart';
import 'package:kasir_kutacane/models/user_model.dart';
import 'package:kasir_kutacane/services/auth_service.dart';
import 'package:kasir_kutacane/services/offline_sync_service.dart';
import 'package:kasir_kutacane/services/pending_stock_sync_service.dart';
import 'package:kasir_kutacane/services/stock_api_service.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

enum DatabaseConnectionStatus {
  primaryOnline,
  primaryOfflineSupabaseReady,
  offlineLocal,
  checking,
}

class SupabaseSyncService {
  static final ValueNotifier<DatabaseConnectionStatus> connectionStatusNotifier =
      ValueNotifier<DatabaseConnectionStatus>(DatabaseConnectionStatus.checking);

  static Timer? _statusTimer;
  static Future<void>? _inFlightSupabaseSync;

  static void startMonitoring({Duration interval = const Duration(seconds: 45)}) {
    _statusTimer?.cancel();
    checkConnectionStatus();
    _statusTimer = Timer.periodic(interval, (_) => checkConnectionStatus());
  }

  static void stopMonitoring() {
    _statusTimer?.cancel();
    _statusTimer = null;
  }

  /// Cek cepat apakah server utama Laravel aktif dan dapat dijangkau
  static Future<bool> isPrimaryServerOnline() async {
    try {
      final res = await http
          .get(
            Uri.parse('${ApiConfig.baseUrl}/products'),
            headers: {'Accept': 'application/json'},
          )
          .timeout(const Duration(seconds: 3));
      return res.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  /// Mengecek kesehatan koneksi database utama dan Supabase backup
  static Future<DatabaseConnectionStatus> checkConnectionStatus() async {
    // 1. Cek koneksi ke Primary API (api-v2)
    final bool primaryOnline = await isPrimaryServerOnline();

    if (primaryOnline) {
      connectionStatusNotifier.value = DatabaseConnectionStatus.primaryOnline;
      return DatabaseConnectionStatus.primaryOnline;
    }

    // 2. Jika Primary offline, cek kesiapan Supabase Backup
    bool isSupabaseOnline = false;
    try {
      final supabase = Supabase.instance.client;
      await supabase.from('munit').select('tyunit').limit(1);
      isSupabaseOnline = true;
    } catch (_) {
      isSupabaseOnline = false;
    }

    if (isSupabaseOnline) {
      connectionStatusNotifier.value =
          DatabaseConnectionStatus.primaryOfflineSupabaseReady;
      return DatabaseConnectionStatus.primaryOfflineSupabaseReady;
    }

    // 3. Keduanya offline -> Mode lokal HP
    connectionStatusNotifier.value = DatabaseConnectionStatus.offlineLocal;
    return DatabaseConnectionStatus.offlineLocal;
  }

  /// Sinkronisasi master produk dan data stok dari database utama ke Supabase
  /// Menjaga agar data stok (munit) di Supabase selalu terbarui
  static Future<bool> syncMasterProducts(List<Item> products) async {
    if (products.isEmpty) return false;

    try {
      final supabase = Supabase.instance.client;
      final todayStr = DateTime.now().toIso8601String().substring(0, 10);

      final List<Map<String, dynamic>> records = products
          .where((item) => item.tyunit.isNotEmpty && item.tyunit != '00-123')
          .map((item) {
        return {
          'tyunit': item.tyunit,
          'ntyunit': item.name,
          'hjual': item.price,
          'stock': item.stock,
          'kdklp': item.kelompok,
          'kuota': item.kuota,
          'terjual': item.terjual,
          'sisa_kuota': item.sisaKuota,
          'userup': 'system_sync',
          'tglup': todayStr,
        };
      }).toList();

      if (records.isNotEmpty) {
        await supabase.from('munit').upsert(records);
        debugPrint('Berhasil sinkronisasi ${records.length} produk & data stok ke Supabase.');
      }
      return true;
    } catch (e) {
      debugPrint('Gagal sinkronisasi produk ke Supabase: $e');
      return false;
    }
  }

  /// Mengambil data master produk & stok dari Supabase jika database utama gagal
  static Future<List<Item>> fetchProductsFromSupabase() async {
    try {
      final supabase = Supabase.instance.client;
      final res = await supabase
          .from('munit')
          .select('*')
          .neq('tyunit', '00-123')
          .order('tyunit');

      final list = (res as List).map((json) {
        return Item.fromJson(json as Map<String, dynamic>);
      }).where((p) => p.tyunit.trim().isNotEmpty).toList();

      return list;
    } catch (e) {
      debugPrint('Gagal fetchProductsFromSupabase: $e');
      return [];
    }
  }

  /// Mengambil ringkasan stok kelompok komoditas (Galon, Botol 600, Botol 1500, Gelas)
  /// dari tabel munit Supabase saat server utama sedang offline.
  static Future<List<StockGroup>> fetchStockSummaryFromSupabase() async {
    try {
      final supabase = Supabase.instance.client;
      final res = await supabase
          .from('munit')
          .select('*')
          .neq('tyunit', '00-123')
          .order('tyunit');

      final List<dynamic> list = res as List<dynamic>;
      if (list.isEmpty) return [];

      final Map<String, List<Map<String, dynamic>>> grouped = {};
      for (final raw in list) {
        final map = raw as Map<String, dynamic>;
        final kdklp = map['kdklp']?.toString().toUpperCase();
        if (kdklp == null || kdklp.isEmpty) continue;
        grouped.putIfAbsent(kdklp, () => []).add(map);
      }

      const order = ['GALON', 'BOTOL_600', 'BOTOL_1500', 'GELAS'];
      final List<StockGroup> result = [];

      for (final groupKey in order) {
        final items = grouped[groupKey];
        if (items == null || items.isEmpty) continue;

        int maxKuota = 0;
        int totalTerjual = 0;
        int sisaStock = 0;
        List<StockVariantDetail> rincian = [];

        for (final it in items) {
          final kuota = (it['kuota'] is num)
              ? (it['kuota'] as num).toInt()
              : (int.tryParse(it['kuota']?.toString() ?? '0') ?? 0);
          if (kuota > maxKuota) maxKuota = kuota;

          final terjual = (it['terjual'] is num)
              ? (it['terjual'] as num).toInt()
              : (int.tryParse(it['terjual']?.toString() ?? '0') ?? 0);
          totalTerjual += terjual;

          final sisa = (it['sisa_kuota'] is num)
              ? (it['sisa_kuota'] as num).toInt()
              : (int.tryParse(it['sisa_kuota']?.toString() ?? '0') ?? 0);
          final stock = (it['stock'] is num)
              ? (it['stock'] as num).toInt()
              : (int.tryParse(it['stock']?.toString() ?? '0') ?? 0);
          final currentSisa = sisa > 0 ? sisa : stock;
          if (currentSisa > sisaStock) sisaStock = currentSisa;

          rincian.add(StockVariantDetail(
            tyunit: it['tyunit']?.toString() ?? '',
            namaProduk: it['ntyunit']?.toString() ?? '',
            harga: (it['hjual'] is num)
                ? (it['hjual'] as num).toDouble()
                : (double.tryParse(it['hjual']?.toString() ?? '0') ?? 0.0),
            terjual: terjual,
          ));
        }

        if (maxKuota == 0 && (sisaStock + totalTerjual) > 0) {
          maxKuota = sisaStock + totalTerjual;
        }

        result.add(StockGroup(
          kelompok: groupKey,
          displayName: StockGroup.getDisplayName(groupKey),
          unitName: StockGroup.getUnitName(groupKey),
          stockAwal: maxKuota,
          totalTerjual: totalTerjual,
          sisaStock: sisaStock,
          jumlahProduk: items.length,
          rincianProduk: rincian,
        ));
      }

      return result;
    } catch (e) {
      debugPrint('Gagal fetchStockSummaryFromSupabase: $e');
      return [];
    }
  }

  /// Mengurangi sisa kuota & stock pada tabel munit di Supabase saat transaksi offline dibuat
  static Future<void> decrementSupabaseStock(List<TransactionItem> items) async {
    if (items.isEmpty) return;
    try {
      final supabase = Supabase.instance.client;
      final res = await supabase.from('munit').select('*');
      final List<Map<String, dynamic>> allMunit =
          List<Map<String, dynamic>>.from(res as List);

      final Map<String, int> qtyPerKelompok = {};
      final Map<String, int> qtyPerTyunit = {};

      for (final item in items) {
        final totalQty = item.quantity + item.bonus;
        if (totalQty <= 0) continue;

        final tyunit = item.tyunit?.trim().toUpperCase() ?? '';
        final matched = allMunit.firstWhere(
          (m) => m['tyunit']?.toString().toUpperCase() == tyunit,
          orElse: () => {},
        );

        final kdklp = matched['kdklp']?.toString().toUpperCase() ?? '';
        if (kdklp.isNotEmpty) {
          qtyPerKelompok[kdklp] = (qtyPerKelompok[kdklp] ?? 0) + totalQty;
        }
        if (tyunit.isNotEmpty) {
          qtyPerTyunit[tyunit] = (qtyPerTyunit[tyunit] ?? 0) + totalQty;
        }
      }

      final List<Map<String, dynamic>> updates = [];
      for (final row in allMunit) {
        final kdklp = row['kdklp']?.toString().toUpperCase() ?? '';
        final tyunit = row['tyunit']?.toString().toUpperCase() ?? '';
        final int deductionForGroup = qtyPerKelompok[kdklp] ?? 0;
        final int deductionForVariant = qtyPerTyunit[tyunit] ?? 0;

        if (deductionForGroup > 0 || deductionForVariant > 0) {
          final currentSisa = (row['sisa_kuota'] is num)
              ? (row['sisa_kuota'] as num).toInt()
              : (int.tryParse(row['sisa_kuota']?.toString() ?? '0') ?? 0);
          final currentStock = (row['stock'] is num)
              ? (row['stock'] as num).toInt()
              : (int.tryParse(row['stock']?.toString() ?? '0') ?? 0);
          final currentTerjual = (row['terjual'] is num)
              ? (row['terjual'] as num).toInt()
              : (int.tryParse(row['terjual']?.toString() ?? '0') ?? 0);

          final newSisa = (currentSisa - deductionForGroup).clamp(0, 999999);
          final newStock = (currentStock - deductionForGroup).clamp(0, 999999);
          final newTerjual = currentTerjual + deductionForVariant;

          updates.add({
            'tyunit': row['tyunit'],
            'ntyunit': row['ntyunit'],
            'hjual': row['hjual'],
            'stock': newStock,
            'kdklp': row['kdklp'],
            'kuota': row['kuota'],
            'terjual': newTerjual,
            'sisa_kuota': newSisa,
            'userup': 'offline_sale',
            'tglup': DateTime.now().toIso8601String().substring(0, 10),
          });
        }
      }

      if (updates.isNotEmpty) {
        await supabase.from('munit').upsert(updates);
        debugPrint('Berhasil memperbarui stok ${updates.length} produk di Supabase munit.');
      }
    } catch (e) {
      debugPrint('Gagal decrementSupabaseStock: $e');
    }
  }

  /// Memperbarui kuota stok awal pada tabel munit di Supabase saat server utama offline
  static Future<bool> setStockAwalToSupabase({
    required String kelompok,
    required int stockAwal,
    bool resetTerjual = false,
  }) async {
    try {
      final supabase = Supabase.instance.client;
      final res = await supabase
          .from('munit')
          .select('*')
          .ilike('kdklp', kelompok.toUpperCase());

      final List<Map<String, dynamic>> rows =
          List<Map<String, dynamic>>.from(res as List);

      if (rows.isEmpty) {
        debugPrint('setStockAwalToSupabase: tidak ada baris ditemukan untuk kdklp=$kelompok');
        return false;
      }

      final todayStr = DateTime.now().toIso8601String().substring(0, 10);
      final List<Map<String, dynamic>> updates = [];

      for (final row in rows) {
        final currentTerjual = (row['terjual'] is num)
            ? (row['terjual'] as num).toInt()
            : (int.tryParse(row['terjual']?.toString() ?? '0') ?? 0);

        final newTerjual = resetTerjual ? 0 : currentTerjual;
        final newSisa = (stockAwal - newTerjual).clamp(0, 999999);

        updates.add({
          'tyunit': row['tyunit'],
          'ntyunit': row['ntyunit'],
          'hjual': row['hjual'],
          'stock': newSisa,
          'kdklp': row['kdklp'],
          'kuota': stockAwal,
          'terjual': newTerjual,
          'sisa_kuota': newSisa,
          'userup': AuthService.currentUser?.username ?? 'admin_offline',
          'tglup': todayStr,
        });
      }

      if (updates.isNotEmpty) {
        await supabase.from('munit').upsert(updates);
        debugPrint('Berhasil update stok awal $kelompok = $stockAwal ke Supabase munit (${updates.length} produk).');
        return true;
      }
      return false;
    } catch (e) {
      debugPrint('Gagal setStockAwalToSupabase: $e');
      return false;
    }
  }

  /// Menambah pasokan stok masuk pada tabel munit di Supabase saat server utama offline
  static Future<bool> addStockMasukToSupabase({
    required String kelompok,
    required int tambahanQty,
    String? keterangan,
  }) async {
    try {
      final supabase = Supabase.instance.client;
      final res = await supabase
          .from('munit')
          .select('*')
          .ilike('kdklp', kelompok.toUpperCase());

      final List<Map<String, dynamic>> rows =
          List<Map<String, dynamic>>.from(res as List);

      if (rows.isEmpty) {
        debugPrint('addStockMasukToSupabase: tidak ada baris ditemukan untuk kdklp=$kelompok');
        return false;
      }

      final todayStr = DateTime.now().toIso8601String().substring(0, 10);
      final List<Map<String, dynamic>> updates = [];

      for (final row in rows) {
        final currentKuota = (row['kuota'] is num)
            ? (row['kuota'] as num).toInt()
            : (int.tryParse(row['kuota']?.toString() ?? '0') ?? 0);
        final currentSisa = (row['sisa_kuota'] is num)
            ? (row['sisa_kuota'] as num).toInt()
            : (int.tryParse(row['sisa_kuota']?.toString() ?? '0') ?? 0);
        final currentStock = (row['stock'] is num)
            ? (row['stock'] as num).toInt()
            : (int.tryParse(row['stock']?.toString() ?? '0') ?? 0);
        final currentTerjual = (row['terjual'] is num)
            ? (row['terjual'] as num).toInt()
            : (int.tryParse(row['terjual']?.toString() ?? '0') ?? 0);

        final newKuota = currentKuota + tambahanQty;
        final newSisa = (currentSisa > 0 ? currentSisa : currentStock) + tambahanQty;

        updates.add({
          'tyunit': row['tyunit'],
          'ntyunit': row['ntyunit'],
          'hjual': row['hjual'],
          'stock': newSisa,
          'kdklp': row['kdklp'],
          'kuota': newKuota,
          'terjual': currentTerjual,
          'sisa_kuota': newSisa,
          'userup': AuthService.currentUser?.username ?? 'admin_offline',
          'tglup': todayStr,
        });
      }

      if (updates.isNotEmpty) {
        await supabase.from('munit').upsert(updates);
        debugPrint('Berhasil tambah pasokan $kelompok (+$tambahanQty) ke Supabase munit (${updates.length} produk).');
        return true;
      }
      return false;
    } catch (e) {
      debugPrint('Gagal addStockMasukToSupabase: $e');
      return false;
    }
  }

  /// Menyelesaikan user_id yang tepat dari nama sales di Supabase (agar nota Sales
  /// tidak berubah menjadi milik Admin/sales lain ketika sinkronisasi berjalan).
  static int? resolveUserIdForSupabaseTransaction(
    Map<String, dynamic> trxMap,
    List<UserModel> users, {
    int? fallbackUserId,
  }) {
    final rawUid = trxMap['user_id'];
    if (rawUid != null) {
      final parsed = rawUid is num
          ? rawUid.toInt()
          : int.tryParse(rawUid.toString());
      if (parsed != null && parsed > 0) return parsed;
    }

    final rawName = (trxMap['user_name'] ?? trxMap['sales_name'] ?? '')
        .toString()
        .trim()
        .toLowerCase();
    final rawNoSpace = rawName.replaceAll(' ', '');
    if (rawName.isNotEmpty && rawName != 'null' && users.isNotEmpty) {
      for (final u in users) {
        final uName = u.name.trim().toLowerCase();
        final uUsername = u.username.trim().toLowerCase();
        final uEmailPrefix = u.email.contains('@')
            ? u.email.split('@').first.trim().toLowerCase()
            : '';
        if (rawName == uName ||
            (uUsername.isNotEmpty && rawName == uUsername) ||
            (uName.isNotEmpty && rawNoSpace == uName.replaceAll(' ', '')) ||
            (uEmailPrefix.isNotEmpty && rawName == uEmailPrefix)) {
          return u.id;
        }
      }
    }

    return fallbackUserId;
  }

  /// Memastikan apakah satu baris buffer transaksi di Supabase memang milik [user] aktif.
  static bool isSupabaseRowOwnedByUser(
    Map<String, dynamic> trxMap,
    List<UserModel> users,
    UserModel user,
  ) {
    final resolvedUid = resolveUserIdForSupabaseTransaction(trxMap, users);
    final rawName = (trxMap['user_name'] ?? trxMap['sales_name'])?.toString();
    return AuthService.doesTransactionOwnerMatch(
      trxUserId: resolvedUid,
      trxUserName: rawName,
      user: user,
    );
  }

  /// Sinkronisasi otomatis transaksi yang tercatat di Supabase ke Server Utama (Laravel)
  /// dan membersihkan buffer transaksi (transaksi & transaksi_items) di Supabase setelah data cocok.
  /// ISOLASI PER SALES: Setiap perangkat/user HANYA menyinkronkan nota Supabase miliknya sendiri
  /// sehingga bearer token pengirim selalu sesuai pemilik asli (Sales 1 / Sales 2 / Admin).
  /// PENTING: Data master stok (munit) TIDAK PERNAH DIHAPUS.
  static Future<void> syncSupabaseTransactionsToServer() {
    if (_inFlightSupabaseSync != null) {
      return _inFlightSupabaseSync!;
    }
    final future = _executeSyncSupabaseTransactionsToServer();
    _inFlightSupabaseSync = future;
    future.whenComplete(() {
      if (identical(_inFlightSupabaseSync, future)) {
        _inFlightSupabaseSync = null;
      }
    });
    return future;
  }

  static Future<void> _executeSyncSupabaseTransactionsToServer() async {
    // 1. Sinkronkan antrean penambahan / perubahan stok offline (TAMBAH_PASOKAN / SET_STOK_AWAL)
    try {
      await PendingStockSyncService.syncPendingStockEntries();
    } catch (e) {
      debugPrint('Sync pending stock entries error: $e');
    }

    final currentUser = AuthService.currentUser;
    if (currentUser == null) return;

    // 2. Sinkronkan buffer transaksi milik user yang sedang login saja
    try {
      final supabase = Supabase.instance.client;
      final trxList = await supabase.from('transaksi').select('*');
      if (trxList.isEmpty) return;

      final headers = await AuthService.getAuthHeaders();
      final String apiUrl = '${ApiConfig.baseUrl}/transaksi';

      // Ambil daftar user & transaksi server sekali untuk resolve user_id + cek duplikat
      List<UserModel> serverUsers = [];
      try {
        serverUsers = await AuthService.fetchUsers();
      } catch (_) {}

      final ownRows = trxList
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .where((row) => isSupabaseRowOwnedByUser(row, serverUsers, currentUser))
          .toList();

      if (ownRows.isEmpty) return;

      debugPrint(
          'Ditemukan ${ownRows.length} transaksi Supabase milik ${currentUser.name} untuk disinkronkan.');

      List<Transaction> serverTransactions = [];
      bool fetchedServerList = false;
      try {
        final listRes = await http
            .get(Uri.parse(apiUrl), headers: headers)
            .timeout(const Duration(seconds: 6));
        if (listRes.statusCode == 200) {
          final dynamic decoded = jsonDecode(listRes.body);
          if (decoded is List) {
            serverTransactions = decoded
                .map<Transaction>((j) => Transaction.fromJson(j as Map<String, dynamic>))
                .toList();
            fetchedServerList = true;
          }
        }
      } catch (_) {}

      bool syncedNewTransaction = false;

      for (final trxMap in ownRows) {
        final String idTransaksi = trxMap['id_transaksi']?.toString() ?? '';
        if (idTransaksi.isEmpty) continue;

        final itemsRes = await supabase
            .from('transaksi_items')
            .select('*')
            .eq('id_transaksi', idTransaksi);
        final List<dynamic> itemsList = itemsRes as List<dynamic>;

        final candidateItems = itemsList.map((it) {
          final itemMap = it as Map<String, dynamic>;
          return TransactionItem.fromData(
            name: itemMap['nama_barang']?.toString() ?? '',
            price: (itemMap['harga'] is num)
                ? (itemMap['harga'] as num).toDouble()
                : (double.tryParse(itemMap['harga']?.toString() ?? '0') ?? 0.0),
            quantity: (itemMap['quantity'] is num)
                ? (itemMap['quantity'] as num).toInt()
                : (int.tryParse(itemMap['quantity']?.toString() ?? '1') ?? 1),
            bonus: (itemMap['bonus'] is num)
                ? (itemMap['bonus'] as num).toInt()
                : (int.tryParse(itemMap['bonus']?.toString() ?? '0') ?? 0),
            tyunit: itemMap['tyunit']?.toString(),
          );
        }).toList();

        final resolvedUserId = resolveUserIdForSupabaseTransaction(
          trxMap,
          serverUsers,
          fallbackUserId: currentUser.id,
        );
        final resolvedUserName = (trxMap['user_name'] ??
                trxMap['sales_name'] ??
                currentUser.name)
            ?.toString();

        final rawDateStr = trxMap['tanggal']?.toString() ??
            trxMap['date']?.toString() ??
            DateTime.now().toIso8601String();
        final candidateTrx = Transaction(
          id: idTransaksi,
          id_transaksi: idTransaksi,
          customerName: (trxMap['customer_name'] ?? trxMap['customerName'] ?? '').toString(),
          alamat: (trxMap['alamat'] ?? '').toString(),
          date: Transaction.parseServerDate(rawDateStr),
          total: (trxMap['total'] is num)
              ? (trxMap['total'] as num).toDouble()
              : (double.tryParse(trxMap['total']?.toString() ?? '0') ?? 0.0),
          status: (trxMap['status'] ?? 'LUNAS').toString(),
          items: candidateItems,
          userId: resolvedUserId,
          userName: resolvedUserName,
        );

        // Cek apakah transaksi (pemilik cocok + ID atau Fingerprint identik) sudah ada di server utama
        bool alreadyExists = fetchedServerList &&
            serverTransactions.any(
              (srv) => OfflineSyncService.isSameTransaction(candidateTrx, srv),
            );

        if (!alreadyExists) {
          alreadyExists = await OfflineSyncService.checkSameTransactionOnServerById(
            candidateTrx,
            idTransaksi,
            headers,
          );
        }

        if (alreadyExists) {
          // Data transaksi sudah masuk dan cocok di server utama -> Hapus buffer milik user ini
          try {
            await supabase.from('transaksi_items').delete().eq('id_transaksi', idTransaksi);
            await supabase.from('transaksi').delete().eq('id_transaksi', idTransaksi);
            await OfflineSyncService.removePendingTransaction(
              idTransaksi,
              ownerUserId: resolvedUserId,
              ownerUserName: resolvedUserName,
            );
            debugPrint('Anti-Duplikasi: Transaksi $idTransaksi sudah ada di Laravel. Buffer Supabase dibersihkan.');
          } catch (e) {
            debugPrint('Gagal membersihkan buffer Supabase untuk $idTransaksi: $e');
          }
          continue;
        }

        String postId = idTransaksi;
        if (serverTransactions.any((srv) => srv.id_transaksi.trim() == postId.trim())) {
          postId = await OfflineSyncService.resolveCollisionFreeTransactionId(
            candidateTrx.date,
            postId,
            serverTransactions,
          );
          debugPrint('Tabrakan ID Supabase terdeteksi ($idTransaksi -> $postId)');
        }

        // Transaksi belum ada di server utama -> Kirim ke Laravel memakai token pemilik transaksi
        try {
          final formattedDate =
              DateFormat('yyyy-MM-dd HH:mm:ss').format(candidateTrx.date);

          Map<String, dynamic> buildPayload(String useId) => {
            'id_transaksi': useId,
            'customerName': candidateTrx.customerName,
            'customer_name': candidateTrx.customerName,
            'alamat': candidateTrx.alamat,
            'date': formattedDate,
            'tanggal': formattedDate,
            'user_id': resolvedUserId,
            'user_name': resolvedUserName,
            'total': trxMap['total'] ?? 0,
            'status': candidateTrx.status,
            if (trxMap['tanggal_pelunasan'] != null)
              'tanggal_pelunasan': trxMap['tanggal_pelunasan'],
            'items': itemsList.map((it) {
              final itemMap = it as Map<String, dynamic>;
              return {
                'tyunit': itemMap['tyunit'] ?? 'BV01',
                'name': itemMap['nama_barang'] ?? '',
                'nama_barang': itemMap['nama_barang'] ?? '',
                'price': itemMap['harga'] ?? 0,
                'quantity': itemMap['quantity'] ?? 1,
                'bonus': itemMap['bonus'] ?? 0,
                'subtotal': itemMap['subtotal'] ?? 0,
              };
            }).toList(),
          };

          var postRes = await http
              .post(
                Uri.parse(apiUrl),
                headers: headers,
                body: jsonEncode(buildPayload(postId)),
              )
              .timeout(const Duration(seconds: 10));

          var isDuplicate = postRes.statusCode == 409 ||
              postRes.body.contains('Duplicate entry') ||
              postRes.body.contains('1062') ||
              postRes.body.toLowerCase().contains('already exists');

          if (isDuplicate) {
            final sameExists = await OfflineSyncService.checkSameTransactionOnServerById(
              candidateTrx,
              postId,
              headers,
            );
            if (!sameExists) {
              postId = await OfflineSyncService.resolveCollisionFreeTransactionId(
                candidateTrx.date,
                postId,
                serverTransactions,
              );
              debugPrint('Retry POST Supabase dengan ID baru akibat tabrakan: $postId');
              postRes = await http
                  .post(
                    Uri.parse(apiUrl),
                    headers: headers,
                    body: jsonEncode(buildPayload(postId)),
                  )
                  .timeout(const Duration(seconds: 10));
              isDuplicate = postRes.statusCode == 409 ||
                  postRes.body.contains('Duplicate entry') ||
                  postRes.body.contains('1062') ||
                  postRes.body.toLowerCase().contains('already exists');
            }
          }

          if (postRes.statusCode == 200 || postRes.statusCode == 201 || isDuplicate) {
            // Berhasil tersimpan di server utama -> Hapus buffer transaksi di Supabase & lokal
            await supabase.from('transaksi_items').delete().eq('id_transaksi', idTransaksi);
            await supabase.from('transaksi').delete().eq('id_transaksi', idTransaksi);
            await OfflineSyncService.removePendingTransaction(
              idTransaksi,
              ownerUserId: resolvedUserId,
              ownerUserName: resolvedUserName,
            );
            candidateTrx.id = postId;
            candidateTrx.id_transaksi = postId;
            serverTransactions.add(candidateTrx);
            fetchedServerList = true;
            syncedNewTransaction = true;
            debugPrint('Berhasil sync transaksi $postId (user_id=$resolvedUserId) ke Laravel & buffer Supabase dihapus.');
          } else {
            debugPrint('Gagal sync $idTransaksi ke server utama: ${postRes.statusCode} - ${postRes.body}');
          }
        } catch (postErr) {
          debugPrint('Error sync transaksi $idTransaksi: $postErr');
        }
      }

      // Perbarui stok master (munit) di Supabase dengan stok hasil rekonsiliasi terbaru
      if (syncedNewTransaction) {
        try {
          StockApiService.invalidateCache();
          final latestProducts = await StockApiService.fetchProducts();
          if (latestProducts.isNotEmpty) {
            await syncMasterProducts(latestProducts);
            debugPrint('Stok di Supabase munit berhasil disinkronkan kembali dengan data teraudit.');
          }
        } catch (e) {
          debugPrint('Catatan: Gagal memperbarui munit setelah sync: $e');
        }
      }
    } catch (e) {
      debugPrint('syncSupabaseTransactionsToServer error: $e');
    }
  }

  /// Mengambil transaksi dari Supabase cadangan (dengan detail items & sales_name).
  /// Jika [currentUserOnly] = true dan akun aktif adalah Sales (bukan Admin),
  /// HANYA mengembalikan transaksi milik Sales tersebut agar nota antar-sales tidak tercampur.
  static Future<List<Transaction>> fetchTransactionsFromSupabase({
    bool currentUserOnly = true,
    bool todayOnly = false,
  }) async {
    try {
      final supabase = Supabase.instance.client;
      final todayStr = DateFormat('yyyy-MM-dd').format(DateTime.now());
      final currentUser = AuthService.currentUser;

      final List<dynamic> list = todayOnly
          ? await supabase
              .from('transaksi')
              .select('*')
              .gte('tanggal', '$todayStr 00:00:00')
              .order('tanggal', ascending: false)
          : await supabase
              .from('transaksi')
              .select('*')
              .order('tanggal', ascending: false);

      List<UserModel> knownUsers = [];
      if (currentUser != null) {
        knownUsers.add(currentUser);
      }
      if (currentUser != null && currentUser.isUserAdmin) {
        try {
          knownUsers = await AuthService.fetchUsers();
        } catch (_) {}
      }

      final List<Map<String, dynamic>> filteredRows = [];
      for (final raw in list) {
        final map = Map<String, dynamic>.from(raw as Map);
        final rawDate = map['tanggal']?.toString() ?? map['date']?.toString();
        final date = Transaction.parseServerDate(rawDate);
        if (todayOnly && DateFormat('yyyy-MM-dd').format(date) != todayStr) {
          continue;
        }
        if (currentUserOnly &&
            currentUser != null &&
            !currentUser.isUserAdmin &&
            !isSupabaseRowOwnedByUser(map, knownUsers, currentUser)) {
          continue;
        }
        filteredRows.add(map);
      }

      if (filteredRows.isEmpty) return [];

      final List<String> idList = filteredRows
          .map((m) => (m['id_transaksi'] ?? '').toString())
          .where((id) => id.isNotEmpty)
          .toList();

      final Map<String, List<TransactionItem>> itemsByTrx = {};
      if (idList.isNotEmpty) {
        try {
          final itemsRes = await supabase
              .from('transaksi_items')
              .select('*')
              .inFilter('id_transaksi', idList);
          for (final it in (itemsRes as List)) {
            final tid = it['id_transaksi']?.toString() ?? '';
            if (tid.isEmpty) continue;
            itemsByTrx.putIfAbsent(tid, () => []).add(
                  TransactionItem.fromData(
                    name: it['nama_barang']?.toString() ?? '',
                    price: (it['harga'] is num)
                        ? (it['harga'] as num).toDouble()
                        : (double.tryParse(it['harga']?.toString() ?? '0') ?? 0.0),
                    quantity: (it['quantity'] is num)
                        ? (it['quantity'] as num).toInt()
                        : (int.tryParse(it['quantity']?.toString() ?? '1') ?? 1),
                    bonus: (it['bonus'] is num)
                        ? (it['bonus'] as num).toInt()
                        : (int.tryParse(it['bonus']?.toString() ?? '0') ?? 0),
                    tyunit: it['tyunit']?.toString(),
                  ),
                );
          }
        } catch (_) {}
      }

      final List<Transaction> transactions = [];
      for (final map in filteredRows) {
        final idTrx = map['id_transaksi']?.toString() ?? '';
        final rawDate = map['tanggal']?.toString() ?? map['date']?.toString();
        final date = Transaction.parseServerDate(rawDate);
        final double total = (map['total'] is num)
            ? (map['total'] as num).toDouble()
            : (double.tryParse(map['total']?.toString() ?? '0') ?? 0.0);
        DateTime? pelunasan;
        if (map['tanggal_pelunasan'] != null &&
            map['tanggal_pelunasan'].toString().isNotEmpty &&
            map['tanggal_pelunasan'].toString() != 'null') {
          pelunasan = Transaction.parseServerDate(map['tanggal_pelunasan'].toString());
        }
        final resolvedUid = resolveUserIdForSupabaseTransaction(
          map,
          knownUsers,
        );
        final rawUserName =
            map['sales_name']?.toString() ?? map['user_name']?.toString();

        transactions.add(Transaction(
          id: idTrx,
          id_transaksi: idTrx,
          customerName: map['customer_name']?.toString() ?? '',
          alamat: map['alamat']?.toString() ?? '',
          date: date,
          total: total,
          status: map['status']?.toString() ?? 'LUNAS',
          tanggalPelunasan: pelunasan,
          items: itemsByTrx[idTrx] ?? [],
          isOffline: true,
          userId: resolvedUid,
          userName: rawUserName,
        ));
      }

      return transactions;
    } catch (e) {
      debugPrint('Gagal fetchTransactionsFromSupabase: $e');
      return [];
    }
  }

  /// Mengambil transaksi hari ini dari Supabase cadangan saat server utama offline
  static Future<List<Transaction>> fetchTodayTransactionsFromSupabase({
    bool currentUserOnly = true,
  }) {
    return fetchTransactionsFromSupabase(
      currentUserOnly: currentUserOnly,
      todayOnly: true,
    );
  }
}
