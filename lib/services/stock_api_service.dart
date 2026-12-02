import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:kasir_kutacane/config/api_config.dart';
import 'package:kasir_kutacane/models/Item.dart';
import 'package:kasir_kutacane/models/stock_group.dart';
import 'package:kasir_kutacane/models/transaction.dart';
import 'package:kasir_kutacane/services/auth_service.dart';
import 'package:kasir_kutacane/services/offline_sync_service.dart';
import 'package:kasir_kutacane/services/pending_stock_sync_service.dart';
import 'package:kasir_kutacane/services/supabase_sync_service.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class StockReconciliationOutput {
  final List<StockGroup> groups;
  final Map<String, int> reconciledTerjualByTyunit;
  final Map<String, int> reconciledSisaByKelompok;
  final bool wasAdjusted;
  final List<String> adjustmentNotes;

  StockReconciliationOutput({
    required this.groups,
    required this.reconciledTerjualByTyunit,
    required this.reconciledSisaByKelompok,
    required this.wasAdjusted,
    required this.adjustmentNotes,
  });
}

class StockApiService {
  static String get baseUrl => ApiConfig.baseUrl;

  /// Tanggal baseline perhitungan kumulatif stok sistem v2 sesuai audit historis server
  static final DateTime auditBaselineDate = DateTime(2026, 11, 10);

  // Cache singkat dalam memori (TTL 3 detik) untuk menghindari request ganda dalam 1 siklus refresh UI
  static DateTime? _lastFetchTime;
  static List<Transaction>? _cachedServerTransactions;
  static Map<String, dynamic>? _cachedFullMonitoring;

  static void invalidateCache() {
    _lastFetchTime = null;
    _cachedServerTransactions = null;
    _cachedFullMonitoring = null;
  }

  static bool get _isCacheValid =>
      _lastFetchTime != null &&
      DateTime.now().difference(_lastFetchTime!).inSeconds < 3;

  /// Helper resolusi kelompok komoditas fisik dari kode varian / nama item
  static String resolveKelompok(String? tyunit, [String? itemName]) {
    final code = (tyunit ?? '').toUpperCase().trim();
    final name = (itemName ?? '').toLowerCase();
    if (code.contains('BV01') ||
        code.contains('BV02') ||
        code.contains('BV03') ||
        code.contains('BV04') ||
        code.contains('BV05') ||
        code.contains('BV06') ||
        code.contains('BV07') ||
        name.contains('galon')) {
      return 'GALON';
    }
    if (code.contains('BV08') ||
        code.contains('BV09') ||
        code.contains('BV10') ||
        code.contains('BV11') ||
        code.contains('BV12') ||
        code.contains('BV13') ||
        code.contains('BV25') ||
        name.contains('600')) {
      return 'BOTOL_600';
    }
    if (code.contains('BV14') ||
        code.contains('BV15') ||
        code.contains('BV16') ||
        code.contains('BV17') ||
        name.contains('1,5') ||
        name.contains('1.5') ||
        name.contains('1500')) {
      return 'BOTOL_1500';
    }
    if (code.contains('BV18') ||
        code.contains('BV19') ||
        code.contains('BV20') ||
        code.contains('BV21') ||
        code.contains('BV22') ||
        code.contains('BV23') ||
        code.contains('BV24') ||
        code.contains('BV26') ||
        name.contains('gelas')) {
      return 'GELAS';
    }
    return '';
  }

  /// Fungsi murni untuk menyinkronkan ulang data ringkasan stok server (`stock-summary`)
  /// dengan transaksi aktual (`transaksi` sejak 2026-11-10) dan histori `stock-monitoring`
  /// agar ketidak-sinkronan akibat delete transaksi di backend (bug +terjual) maupun antrean offline
  /// terkoreksi otomatis di aplikasi mobile.
  static StockReconciliationOutput reconcileWithAuditData({
    required List<StockGroup> serverGroups,
    required List<Transaction> serverTransactions,
    List<dynamic> monitoringDaily = const [],
    List<Transaction> offlinePendingTransactions = const [],
    List<PendingStockEntry> pendingStockEntries = const [],
  }) {
    // 1. Hitung total stok masuk historis per kelompok dari monitoring harian (sejak 09 Nov)
    final Map<String, int> monSumTambahan = {};
    for (final day in monitoringDaily) {
      if (day is! Map) continue;
      final rincian = day['rincian'];
      if (rincian is! List) continue;
      for (final r in rincian) {
        if (r is! Map) continue;
        final k = (r['kdklp'] ?? '').toString().toUpperCase();
        if (k.isEmpty) continue;
        final tmbh = (r['stok_tambahan'] as num?)?.toInt() ??
            (int.tryParse(r['stok_tambahan']?.toString() ?? '0') ?? 0);
        monSumTambahan[k] = (monSumTambahan[k] ?? 0) + tmbh;
      }
    }

    // 2. Hitung penjualan aktual per varian (tyunit) dan per kelompok dari transaksi nyata (>= 2026-11-10)
    final Map<String, int> actualByTyunit = {};
    final Map<String, int> actualByKelompok = {};
    for (final trx in serverTransactions) {
      if (trx.date.isBefore(auditBaselineDate)) continue;
      for (final item in trx.items) {
        final ty = OfflineSyncService.resolveItemTyunit(
          item.tyunit,
          item.name,
          item.price,
        ).toUpperCase();
        final k = resolveKelompok(ty, item.name);
        final outQty = item.quantity + item.bonus;
        if (ty.isNotEmpty) {
          actualByTyunit[ty] = (actualByTyunit[ty] ?? 0) + outQty;
        }
        if (k.isNotEmpty) {
          actualByKelompok[k] = (actualByKelompok[k] ?? 0) + outQty;
        }
      }
    }

    // 3. Tambahkan transaksi offline pending yang belum masuk server (ID & fingerprint belum ada)
    final Map<String, int> unmergedOfflineByKelompok = {};
    final Map<String, int> unmergedOfflineByTyunit = {};
    for (final pendingTrx in offlinePendingTransactions) {
      final existsOnServer = serverTransactions.any(
        (srv) => OfflineSyncService.isSameTransaction(pendingTrx, srv),
      );
      if (existsOnServer) continue;

      for (final item in pendingTrx.items) {
        final ty = OfflineSyncService.resolveItemTyunit(
          item.tyunit,
          item.name,
          item.price,
        ).toUpperCase();
        final k = resolveKelompok(ty, item.name);
        final outQty = item.quantity + item.bonus;
        if (ty.isNotEmpty) {
          unmergedOfflineByTyunit[ty] =
              (unmergedOfflineByTyunit[ty] ?? 0) + outQty;
          if (!pendingTrx.date.isBefore(auditBaselineDate)) {
            actualByTyunit[ty] = (actualByTyunit[ty] ?? 0) + outQty;
          }
        }
        if (k.isNotEmpty) {
          unmergedOfflineByKelompok[k] =
              (unmergedOfflineByKelompok[k] ?? 0) + outQty;
          if (!pendingTrx.date.isBefore(auditBaselineDate)) {
            actualByKelompok[k] = (actualByKelompok[k] ?? 0) + outQty;
          }
        }
      }
    }

    // 4. Tambahkan pasokan stok offline yang belum tersinkron ke server
    final Map<String, int> pendingMasukByKelompok = {};
    for (final entry in pendingStockEntries) {
      final k = entry.kdklp.toUpperCase();
      if (entry.jenisAksi == 'TAMBAH_PASOKAN') {
        pendingMasukByKelompok[k] =
            (pendingMasukByKelompok[k] ?? 0) + entry.jumlah;
      }
    }

    // 5. Rekonsiliasi tiap kelompok komoditas
    final List<StockGroup> reconciledGroups = [];
    final Map<String, int> reconciledTerjualByTyunit = {};
    final Map<String, int> reconciledSisaByKelompok = {};
    final List<String> notes = [];
    bool wasAdjusted = false;

    for (final g in serverGroups) {
      final k = g.kelompok.toUpperCase();
      final pendingIn = pendingMasukByKelompok[k] ?? 0;
      final pendingOut = unmergedOfflineByKelompok[k] ?? 0;
      final monTambahan = monSumTambahan[k] ?? 0;

      // Cek apakah sistem berjalan dalam mode kumulatif penuh sejak 09 Nov
      // (belum pernah di-reset ke saldo shift baru). Jika monTambahan == 0 (misal gagal fetch monitoring),
      // jangan koreksi terjual kumulatif kecuali ada selisih pending offline.
      final bool isCumulativeMode = monTambahan > 0 &&
          (g.stockAwal == monTambahan ||
              (g.stockAwal + pendingIn) == (monTambahan + pendingIn));

      final int effectiveStockAwal = g.stockAwal + pendingIn;
      int effectiveTotalTerjual;
      List<StockVariantDetail> effectiveRincian;

      if (isCumulativeMode && actualByKelompok.containsKey(k)) {
        final actualTerj = actualByKelompok[k]!;
        if (g.totalTerjual != actualTerj) {
          wasAdjusted = true;
          notes.add(
            '$k terjual server (${g.totalTerjual}) disinkronkan ke transaksi aktual ($actualTerj)',
          );
        }
        effectiveTotalTerjual = actualTerj;
        effectiveRincian = g.rincianProduk.map((v) {
          final ty = v.tyunit.toUpperCase();
          final actualVarTerj = actualByTyunit[ty] ?? 0;
          if (v.terjual != actualVarTerj) {
            wasAdjusted = true;
          }
          reconciledTerjualByTyunit[ty] = actualVarTerj;
          return StockVariantDetail(
            tyunit: v.tyunit,
            namaProduk: v.namaProduk,
            harga: v.harga,
            terjual: actualVarTerj,
          );
        }).toList();
      } else {
        effectiveTotalTerjual = g.totalTerjual + pendingOut;
        effectiveRincian = g.rincianProduk.map((v) {
          final ty = v.tyunit.toUpperCase();
          final adjTerj = v.terjual + (unmergedOfflineByTyunit[ty] ?? 0);
          reconciledTerjualByTyunit[ty] = adjTerj;
          return StockVariantDetail(
            tyunit: v.tyunit,
            namaProduk: v.namaProduk,
            harga: v.harga,
            terjual: adjTerj,
          );
        }).toList();
        if (pendingOut > 0 || pendingIn > 0) {
          wasAdjusted = true;
        }
      }

      final int effectiveSisa =
          (effectiveStockAwal - effectiveTotalTerjual).clamp(0, 999999);
      reconciledSisaByKelompok[k] = effectiveSisa;

      reconciledGroups.add(
        StockGroup(
          kelompok: g.kelompok,
          displayName: g.displayName,
          unitName: g.unitName,
          stockAwal: effectiveStockAwal,
          totalTerjual: effectiveTotalTerjual,
          sisaStock: effectiveSisa,
          jumlahProduk: g.jumlahProduk,
          rincianProduk: effectiveRincian,
        ),
      );
    }

    return StockReconciliationOutput(
      groups: reconciledGroups,
      reconciledTerjualByTyunit: reconciledTerjualByTyunit,
      reconciledSisaByKelompok: reconciledSisaByKelompok,
      wasAdjusted: wasAdjusted,
      adjustmentNotes: notes,
    );
  }

  static Future<List<Transaction>> _fetchTransactionsForAudit(
      Map<String, String> headers) async {
    if (_isCacheValid && _cachedServerTransactions != null) {
      return _cachedServerTransactions!;
    }
    final res = await http
        .get(ApiConfig.transaksiUri, headers: headers)
        .timeout(const Duration(seconds: 6));
    if (res.statusCode == 200) {
      final List<dynamic> data = jsonDecode(res.body);
      final parsed = data
          .map<Transaction>((j) => Transaction.fromJson(j as Map<String, dynamic>))
          .toList();
      _cachedServerTransactions = parsed;
      _lastFetchTime = DateTime.now();
      return parsed;
    }
    throw Exception('Gagal fetch transaksi audit (${res.statusCode})');
  }

  static Future<Map<String, dynamic>?> _fetchFullMonitoringForAudit(
      Map<String, String> headers) async {
    if (_isCacheValid && _cachedFullMonitoring != null) {
      return _cachedFullMonitoring;
    }
    final res = await http
        .get(ApiConfig.stockMonitoringUri, headers: headers)
        .timeout(const Duration(seconds: 6));
    if (res.statusCode == 200) {
      final decoded = jsonDecode(res.body);
      if (decoded is Map<String, dynamic>) {
        _cachedFullMonitoring = decoded;
        _lastFetchTime = DateTime.now();
        return decoded;
      }
    }
    return null;
  }

  /// Menjalankan rekonsiliasi stok menyeluruh terhadap transaksi aktual, monitoring, dan antrean offline
  static Future<StockReconciliationOutput?> _reconcileGroupsFromServer(
    List<StockGroup> serverGroups,
    Map<String, String> headers,
  ) async {
    try {
      final results = await Future.wait<dynamic>([
        _fetchTransactionsForAudit(headers),
        _fetchFullMonitoringForAudit(headers),
        OfflineSyncService.getPendingTransactions(),
        PendingStockSyncService.getPendingEntries(),
      ]);

      final serverTrx = results[0] as List<Transaction>;
      final monData = results[1] as Map<String, dynamic>?;
      final offlineTrx = results[2] as List<Transaction>;
      final pendingStock = results[3] as List<PendingStockEntry>;
      final dailyList = (monData?['daily'] as List?) ?? const [];

      final reconciled = reconcileWithAuditData(
        serverGroups: serverGroups,
        serverTransactions: serverTrx,
        monitoringDaily: dailyList,
        offlinePendingTransactions: offlineTrx,
        pendingStockEntries: pendingStock,
      );

      if (reconciled.wasAdjusted) {
        debugPrint(
          'StockAuditReconciliation diterapkan: ${reconciled.adjustmentNotes.join("; ")}',
        );
      }
      return reconciled;
    } catch (e) {
      debugPrint('Rekonsiliasi audit dilewati ($e), menggunakan data server langsung.');
      return null;
    }
  }

  /// 1. Ambil Ringkasan Lengkap Kelompok Komoditas Fisik (Stok Awal, Terjual, Sisa, Rincian Varian)
  /// Otomatis disinkronkan dengan hasil audit transaksi & monitoring apabila ada selisih di server.
  static Future<List<StockGroup>> fetchStockSummary() async {
    try {
      final uri = Uri.parse('$baseUrl/stock-summary');
      final headers = await AuthService.getAuthHeaders();
      final response = await http
          .get(uri, headers: headers)
          .timeout(const Duration(seconds: 4));

      if (response.statusCode == 200) {
        final dynamic decoded = jsonDecode(response.body);
        List<dynamic> list;

        if (decoded is Map && decoded.containsKey('groups')) {
          list = decoded['groups'] as List<dynamic>;
        } else if (decoded is List) {
          list = decoded;
        } else {
          list = [];
        }

        final rawGroups = list
            .map((json) => StockGroup.fromJson(json as Map<String, dynamic>))
            .toList();

        final reconciled = await _reconcileGroupsFromServer(rawGroups, headers);
        return reconciled?.groups ?? rawGroups;
      } else {
        throw Exception('Server merespons kode ${response.statusCode}');
      }
    } catch (e) {
      debugPrint('fetchStockSummary gagal ($e), mencoba memuat dari Supabase backup...');
      try {
        final supabaseGroups = await SupabaseSyncService.fetchStockSummaryFromSupabase();
        if (supabaseGroups.isNotEmpty) {
          debugPrint('Berhasil memuat ${supabaseGroups.length} kelompok stok dari Supabase cadangan.');
          return supabaseGroups;
        }
      } catch (errSupabase) {
        debugPrint('Supabase fetchStockSummary error: $errSupabase');
      }
      rethrow;
    }
  }

  /// 2. Set Stok Awal (Kuota Masuk) untuk satu kelompok komoditas fisik
  /// Kuota ini berlaku untuk seluruh pengguna kasir (global shared stock).
  /// - [resetTerjual]: Jika true, counter penjualan varian di kelompok ini akan direset ke 0.
  /// Jika server utama Laravel offline, otomatis fallback ke Supabase munit & antrean pending.
  static Future<Map<String, dynamic>> setStockAwal({
    required String kelompok,
    required int stockAwal,
    bool resetTerjual = false,
  }) async {
    final groupKey = kelompok.toUpperCase();
    final payload = {
      'kelompok': groupKey,
      'stock_awal': stockAwal,
      'reset_terjual': resetTerjual,
    };

    // 1. Coba simpan ke Server Utama Laravel
    try {
      final headers = await AuthService.getAuthHeaders();
      final response = await http
          .post(
            Uri.parse('$baseUrl/stock-awal'),
            headers: headers,
            body: jsonEncode(payload),
          )
          .timeout(const Duration(seconds: 5));

      if (response.statusCode == 200 || response.statusCode == 201) {
        invalidateCache();
        final decoded = jsonDecode(response.body);

        // Sinkronkan ke Supabase & cache lokal secara non-blocking
        unawaited(SupabaseSyncService.setStockAwalToSupabase(
          kelompok: groupKey,
          stockAwal: stockAwal,
          resetTerjual: resetTerjual,
        ));
        unawaited(OfflineSyncService.updateCachedGroupStock(
          groupKey,
          stockAwal,
          stockAwal,
          resetTerjual: resetTerjual,
        ));

        return decoded is Map<String, dynamic> ? decoded : {'success': true};
      }
    } catch (e) {
      debugPrint('POST /stock-awal gagal ($e), beralih ke fallback Supabase & offline queue...');
    }

    // 2. Fallback: Simpan ke Supabase Backup (munit)
    bool supabaseSuccess = false;
    try {
      supabaseSuccess = await SupabaseSyncService.setStockAwalToSupabase(
        kelompok: groupKey,
        stockAwal: stockAwal,
        resetTerjual: resetTerjual,
      );
    } catch (errSupabase) {
      debugPrint('Fallback Supabase setStockAwal error: $errSupabase');
    }

    // 3. Masukkan ke Antrean Pending Sync (agar saat server Laravel menyala, disinkronkan & monitoring di-sync)
    await PendingStockSyncService.addPendingEntry(
      PendingStockEntry(
        id: 'STOCK-AWAL-${DateTime.now().millisecondsSinceEpoch}',
        timestamp: DateTime.now(),
        kdklp: groupKey,
        jenisAksi: 'SET_STOK_AWAL',
        jumlah: stockAwal,
        resetTerjual: resetTerjual,
        keterangan: resetTerjual
            ? 'Reset & set stok awal offline ($groupKey = $stockAwal)'
            : 'Set stok awal offline ($groupKey = $stockAwal)',
      ),
    );

    // 4. Update cache produk lokal di HP
    await OfflineSyncService.updateCachedGroupStock(
      groupKey,
      stockAwal,
      stockAwal,
      resetTerjual: resetTerjual,
    );

    return {
      'success': true,
      'is_offline': true,
      'fallback': supabaseSuccess ? 'supabase' : 'local_storage',
      'message': supabaseSuccess
          ? 'Stok awal berhasil disimpan ke database cadangan Supabase (Server utama offline). Data akan otomatis disinkronkan ke server saat menyala.'
          : 'Stok awal tersimpan di penyimpanan offline HP & akan disinkronkan otomatis saat server menyala.',
    };
  }

  /// 2B. Tambah Pasokan Stok Masuk (Restock Fisik di Tengah Hari)
  /// Menggunakan endpoint resmi API-v2 /stock-masuk (terhubung ke tabel stock_entries & stock_monitorings).
  /// Jika server utama Laravel offline, otomatis fallback ke Supabase munit & antrean pending.
  static Future<Map<String, dynamic>> addStockMasuk({
    required String kelompok,
    required int tambahanQty,
    int? currentStockAwal,
    String? keterangan,
  }) async {
    final groupKey = kelompok.toUpperCase();

    // 1. Coba endpoint resmi API-v2 /stock-masuk di server utama
    try {
      final headers = await AuthService.getAuthHeaders();
      final body = jsonEncode({
        'kdklp': groupKey,
        'jumlah': tambahanQty,
        'keterangan': keterangan ?? 'Penambahan pasokan stok $groupKey',
      });
      final res = await http
          .post(ApiConfig.stockMasukUri, headers: headers, body: body)
          .timeout(const Duration(seconds: 5));

      if (res.statusCode == 200 || res.statusCode == 201) {
        invalidateCache();
        final decoded = jsonDecode(res.body);

        // Sinkronkan ke Supabase & cache lokal
        unawaited(SupabaseSyncService.addStockMasukToSupabase(
          kelompok: groupKey,
          tambahanQty: tambahanQty,
          keterangan: keterangan,
        ));

        return decoded is Map<String, dynamic> ? decoded : {'success': true};
      }
    } catch (e) {
      debugPrint('POST /stock-masuk gagal ($e), beralih ke fallback Supabase & offline queue...');
    }

    // 2. Fallback: Simpan ke Supabase Backup (munit)
    bool supabaseSuccess = false;
    try {
      supabaseSuccess = await SupabaseSyncService.addStockMasukToSupabase(
        kelompok: groupKey,
        tambahanQty: tambahanQty,
        keterangan: keterangan,
      );
    } catch (errSupabase) {
      debugPrint('Fallback Supabase addStockMasuk error: $errSupabase');
    }

    // 3. Masukkan ke Antrean Pending Sync (agar saat server Laravel menyala, disinkronkan & monitoring di-sync)
    await PendingStockSyncService.addPendingEntry(
      PendingStockEntry(
        id: 'STOCK-MASUK-${DateTime.now().millisecondsSinceEpoch}',
        timestamp: DateTime.now(),
        kdklp: groupKey,
        jenisAksi: 'TAMBAH_PASOKAN',
        jumlah: tambahanQty,
        resetTerjual: false,
        keterangan: keterangan ?? 'Penambahan pasokan stok offline $groupKey',
      ),
    );

    // 4. Update cache produk lokal di HP
    try {
      final cached = await OfflineSyncService.getCachedProducts();
      final matched = cached.where((p) => p.kelompok.toUpperCase() == groupKey).firstOrNull;
      if (matched != null) {
        final newKuota = matched.kuota + tambahanQty;
        final newSisa = (matched.sisaKuota > 0 ? matched.sisaKuota : matched.stock) + tambahanQty;
        await OfflineSyncService.updateCachedGroupStock(groupKey, newKuota, newSisa);
      }
    } catch (_) {}

    return {
      'success': true,
      'is_offline': true,
      'fallback': supabaseSuccess ? 'supabase' : 'local_storage',
      'message': supabaseSuccess
          ? 'Pasokan stok berhasil disimpan ke database cadangan Supabase (Server utama offline). Data akan otomatis disinkronkan ke server saat menyala.'
          : 'Pasokan stok tersimpan di penyimpanan offline HP & akan disinkronkan otomatis saat server menyala.',
    };
  }

  /// 3. Ambil Rincian Barang Terjual (per varian), disinkronkan dengan transaksi aktual
  static Future<Map<String, dynamic>> fetchStockTerjual({
    String? kelompok,
  }) async {
    try {
      final queryParams = <String, String>{};
      if (kelompok != null && kelompok.isNotEmpty) queryParams['kelompok'] = kelompok;

      final uri = Uri.parse('$baseUrl/stock-terjual').replace(queryParameters: queryParams.isEmpty ? null : queryParams);
      final headers = await AuthService.getAuthHeaders();
      final response = await http.get(uri, headers: headers).timeout(const Duration(seconds: 4));

      if (response.statusCode == 200) {
        final decoded = Map<String, dynamic>.from(jsonDecode(response.body) as Map);
        // Sinkronkan terjual tiap varian dengan hasil rekonsiliasi audit
        try {
          final groups = await fetchStockSummary();
          final Map<String, int> reconciledVarMap = {};
          int totalAll = 0;
          for (final g in groups) {
            totalAll += g.totalTerjual;
            for (final v in g.rincianProduk) {
              reconciledVarMap[v.tyunit.toUpperCase()] = v.terjual;
            }
          }

          if (reconciledVarMap.isNotEmpty && decoded['items'] is List) {
            int filteredSum = 0;
            final List<dynamic> updatedItems = (decoded['items'] as List).map((raw) {
              if (raw is! Map) return raw;
              final item = Map<String, dynamic>.from(raw);
              final ty = (item['tyunit'] ?? '').toString().toUpperCase();
              if (reconciledVarMap.containsKey(ty)) {
                item['terjual'] = reconciledVarMap[ty]!;
              }
              final val = (item['terjual'] as num?)?.toInt() ??
                  (int.tryParse(item['terjual']?.toString() ?? '0') ?? 0);
              filteredSum += val;
              return item;
            }).toList();

            decoded['items'] = updatedItems;
            if (kelompok == null || kelompok.isEmpty) {
              decoded['total_terjual_keseluruhan'] =
                  filteredSum > 0 ? filteredSum : totalAll;
            } else {
              decoded['total_terjual_keseluruhan'] = filteredSum;
            }
          }
        } catch (_) {}
        return decoded;
      }
    } catch (e) {
      debugPrint('fetchStockTerjual offline fallback: $e');
    }

    // Fallback aman ketika server offline, agar Future.wait di UI tidak error / macet
    return {
      'success': true,
      'is_offline': true,
      'total_terjual': 0,
      'items': [],
    };
  }

  /// 4. Reset Counter Terjual Kembali ke 0 (Khusus Admin)
  static Future<void> resetStockTerjual({
    String? kelompok,
  }) async {
    final payload = <String, dynamic>{
      if (kelompok != null && kelompok.isNotEmpty) 'kelompok': kelompok,
    };

    final headers = await AuthService.getAuthHeaders();
    final response = await http
        .post(
          Uri.parse('$baseUrl/stock-terjual/reset'),
          headers: headers,
          body: jsonEncode(payload),
        )
        .timeout(const Duration(seconds: 8));

    if (response.statusCode != 200 && response.statusCode != 201) {
      String msg = 'Gagal mereset counter penjualan (${response.statusCode})';
      try {
        final b = jsonDecode(response.body);
        if (b is Map && b.containsKey('message')) msg = b['message'].toString();
      } catch (_) {}
      throw Exception(msg);
    }
    invalidateCache();
  }

  /// 5. Ambil Daftar Produk Boneva Lengkap dengan Info Kuota & Sisa Fisik Hasil Rekonsiliasi
  static Future<List<Item>> fetchProducts() async {
    try {
      final headers = await AuthService.getAuthHeaders();
      final response = await http
          .get(Uri.parse('$baseUrl/products'), headers: headers)
          .timeout(const Duration(seconds: 4));

      if (response.statusCode == 200) {
        final List<dynamic> list = jsonDecode(response.body);
        final products =
            list.map((json) => Item.fromJson(json as Map<String, dynamic>)).toList();

        List<Item> finalProducts = products;
        // Sinkronkan secara ketat kuota, terjual per varian, dan sisa fisik dari rekonsiliasi /stock-summary
        try {
          final groups = await fetchStockSummary();
          final Map<String, StockGroup> groupMap = {};
          final Map<String, int> variantTerjualMap = {};
          for (final g in groups) {
            groupMap[g.kelompok.toUpperCase()] = g;
            for (final v in g.rincianProduk) {
              variantTerjualMap[v.tyunit.toUpperCase()] = v.terjual;
            }
          }

          finalProducts = products.map((p) {
            final gKey = p.kelompok.toUpperCase();
            final tyKey = p.tyunit.toUpperCase();
            final matchedGroup = groupMap[gKey];
            final realGroupStock = matchedGroup?.sisaStock ?? p.sisaKuota;
            final realKuota = matchedGroup?.stockAwal ?? p.kuota;
            final realTerjual = variantTerjualMap[tyKey] ?? p.terjual;

            if (matchedGroup != null || variantTerjualMap.containsKey(tyKey)) {
              return Item(
                tyunit: p.tyunit,
                name: p.name,
                price: p.price,
                stock: realGroupStock,
                kelompok: p.kelompok,
                kuota: realKuota,
                terjual: realTerjual,
                sisaKuota: realGroupStock,
              );
            }
            return p;
          }).toList();
        } catch (_) {}

        // Simpan cache lokal & sinkronkan master data + stock hasil rekonsiliasi ke Supabase Backup
        unawaited(OfflineSyncService.cacheProducts(finalProducts));
        unawaited(SupabaseSyncService.syncMasterProducts(finalProducts));

        return finalProducts;
      } else {
        throw Exception('Server merespons kode ${response.statusCode}');
      }
    } catch (e) {
      debugPrint('Gagal fetch products dari database utama ($e), mencoba Supabase backup...');
      try {
        final backupProducts = await SupabaseSyncService.fetchProductsFromSupabase();
        if (backupProducts.isNotEmpty) {
          debugPrint('Berhasil memuat ${backupProducts.length} produk dari Supabase backup.');
          await OfflineSyncService.cacheProducts(backupProducts);
          return backupProducts;
        }
      } catch (errSupabase) {
        debugPrint('Supabase fetch failed: $errSupabase');
      }
      rethrow;
    }
  }

  /// 6. Update Harga atau Data Varian di Master Stocks
  static Future<void> updateMasterProduct({
    required String tyunit,
    required String name,
    required int price,
  }) async {
    final payload = {
      'TYUNIT': tyunit,
      'NTYUNIT': name,
      'hjual': price,
    };

    final headers = await AuthService.getAuthHeaders();
    final response = await http
        .put(
          ApiConfig.masterStockDetailUri(tyunit),
          headers: headers,
          body: jsonEncode(payload),
        )
        .timeout(const Duration(seconds: 10));

    if (response.statusCode != 200 && response.statusCode != 201) {
      String msg = 'Gagal update data varian (${response.statusCode})';
      try {
        final b = jsonDecode(response.body);
        if (b is Map && b.containsKey('message')) msg = b['message'].toString();
      } catch (_) {}
      throw Exception(msg);
    }

    // Sinkronkan juga ke Supabase Backup jika ada
    try {
      final supabase = Supabase.instance.client;
      await supabase.from('munit').update({
        'ntyunit': name,
        'hjual': price,
        'userup': AuthService.currentUser?.username ?? 'admin',
        'tglup': DateTime.now().toIso8601String().substring(0, 10),
      }).eq('tyunit', tyunit);
    } catch (e) {
      debugPrint('Supabase master update error: $e');
    }

    // Perbarui cache produk lokal di memori & penyimpanan lokal HP
    try {
      await OfflineSyncService.updateCachedProduct(tyunit, name, price.toDouble());
    } catch (e) {
      debugPrint('Update local cached product error: $e');
    }
  }

  /// 7. Mengambil Data Lengkap Monitoring Stok (API-v2 /stock-monitoring)
  /// Mendukung filter ?month=YYYY-MM, ?date=YYYY-MM-DD, ?kdklp=KELOMPOK
  static Future<Map<String, dynamic>> fetchStockMonitoring({
    String? month,
    String? date,
    String? kdklp,
    String? startDate,
    String? endDate,
  }) async {
    final queryParams = <String, String>{};
    if (month != null && month.isNotEmpty) queryParams['month'] = month;
    if (date != null && date.isNotEmpty) queryParams['date'] = date;
    if (kdklp != null && kdklp.isNotEmpty && kdklp.toUpperCase() != 'ALL') {
      queryParams['kdklp'] = kdklp.toUpperCase();
    }
    if (startDate != null && startDate.isNotEmpty) queryParams['start_date'] = startDate;
    if (endDate != null && endDate.isNotEmpty) queryParams['end_date'] = endDate;

    final uri = ApiConfig.stockMonitoringUri.replace(
      queryParameters: queryParams.isEmpty ? null : queryParams,
    );
    final headers = await AuthService.getAuthHeaders();
    final response = await http.get(uri, headers: headers).timeout(const Duration(seconds: 6));

    if (response.statusCode == 200) {
      final decoded = jsonDecode(response.body);
      if (decoded is Map<String, dynamic>) {
        return decoded;
      }
    }
    throw Exception('Gagal memuat monitoring stok (${response.statusCode})');
  }

  /// 8. Khusus Admin: Sinkronisasi Ulang Seluruh Tabel Monitoring Stok dari Transaksi & Update Cache
  static Future<Map<String, dynamic>> syncStockMonitoring() async {
    invalidateCache();
    final headers = await AuthService.getAuthHeaders();
    final response = await http
        .post(ApiConfig.stockMonitoringSyncUri, headers: headers)
        .timeout(const Duration(seconds: 10));

    if (response.statusCode == 200 || response.statusCode == 201) {
      final decoded = jsonDecode(response.body);
      try {
        final products = await fetchProducts();
        if (products.isNotEmpty) {
          await OfflineSyncService.cacheProducts(products);
          await SupabaseSyncService.syncMasterProducts(products);
        }
      } catch (_) {}
      return decoded is Map<String, dynamic> ? decoded : {'success': true};
    }
    throw Exception('Gagal sinkronisasi data monitoring (${response.statusCode})');
  }
}
