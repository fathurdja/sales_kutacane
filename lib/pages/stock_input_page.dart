import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:kasir_kutacane/models/Item.dart';
import 'package:kasir_kutacane/models/stock_group.dart';
import 'package:kasir_kutacane/models/stock_change_log.dart';
import 'package:kasir_kutacane/pages/stock_flow_report_page.dart';
import 'package:kasir_kutacane/services/auth_service.dart';
import 'package:kasir_kutacane/services/offline_sync_service.dart';
import 'package:kasir_kutacane/services/pending_stock_sync_service.dart';
import 'package:kasir_kutacane/services/stock_api_service.dart';
import 'package:kasir_kutacane/services/stock_change_log_service.dart';
import 'package:kasir_kutacane/services/supabase_sync_service.dart';
import 'package:kasir_kutacane/theme/app_theme.dart';

class StockInputPage extends StatefulWidget {
  const StockInputPage({super.key});

  @override
  State<StockInputPage> createState() => _StockInputPageState();
}

class _StockInputPageState extends State<StockInputPage>
    with SingleTickerProviderStateMixin {
  late TabController _tabController;
  final TextEditingController _searchCtrl = TextEditingController();

  List<StockGroup> _stockGroups = [];
  List<Item> _allProducts = [];
  List<Item> _filteredProducts = [];
  Map<String, dynamic> _terjualData = {};


  bool _isLoading = true;
  String? _errorMessage;
  String _selectedTerjualKelompok = 'ALL';

  @override
  void initState() {
    super.initState();
    final isAdmin = AuthService.currentUser?.isAdmin == true;
    _tabController = TabController(length: isAdmin ? 3 : 2, vsync: this);
    _searchCtrl.addListener(_applyProductFilter);
    _loadAllStockData();
  }

  @override
  void dispose() {
    _tabController.dispose();
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadAllStockData() async {
    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    // Pastikan cache di-reset dan antrean stok/transaksi offline/Supabase tersinkronkan lebih dulu
    StockApiService.invalidateCache();
    try {
      await PendingStockSyncService.syncPendingStockEntries()
          .timeout(const Duration(seconds: 4));
    } catch (_) {}
    try {
      await SupabaseSyncService.syncSupabaseTransactionsToServer()
          .timeout(const Duration(seconds: 4));
    } catch (_) {}

    try {
      final results = await Future.wait([
        StockApiService.fetchStockSummary(),
        StockApiService.fetchProducts(),
        StockApiService.fetchStockTerjual(),
      ]);

      final groups = results[0] as List<StockGroup>;
      final products = results[1] as List<Item>;
      final terjual = results[2] as Map<String, dynamic>;

      if (!mounted) return;
      setState(() {
        _stockGroups = groups;
        _allProducts = products;
        _terjualData = terjual;
        _isLoading = false;
      });

      // Simpan ke cache offline HP
      await OfflineSyncService.cacheProducts(products);
      _applyProductFilter();
    } catch (e) {
      debugPrint("Gagal memuat data dari server ($e), memuat fallback Supabase/cache offline...");
      List<StockGroup> fallbackGroups = [];
      try {
        fallbackGroups = await SupabaseSyncService.fetchStockSummaryFromSupabase();
      } catch (errSupabase) {
        debugPrint("Supabase stock summary fallback error: $errSupabase");
      }

      final cached = await OfflineSyncService.getCachedProducts();
      if (!mounted) return;
      setState(() {
        _stockGroups = fallbackGroups;
        _allProducts = cached;
        _isLoading = false;
        _errorMessage = fallbackGroups.isNotEmpty || cached.isNotEmpty
            ? 'Mode Offline / Cadangan: Data dimuat dari Supabase & penyimpanan lokal HP.'
            : 'Gagal menghubungi server: $e';
      });
      _applyProductFilter();
    }
  }

  void _applyProductFilter() {
    final q = _searchCtrl.text.trim().toLowerCase();
    setState(() {
      if (q.isEmpty) {
        _filteredProducts = List.from(_allProducts);
      } else {
        _filteredProducts = _allProducts.where((p) {
          return p.name.toLowerCase().contains(q) ||
              p.tyunit.toLowerCase().contains(q) ||
              p.kelompok.toLowerCase().contains(q);
        }).toList();
      }
    });
  }

  // ===========================================================================
  // MODAL & AKSI: FORM INPUT BARU TAMBAH STOK MASUK (RESTOCK FISIK)
  // ===========================================================================
  Future<void> _openTambahStockDialog(StockGroup group) async {
    if (AuthService.currentUser?.canManageStock != true) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Akses Ditolak: User biasa hanya memiliki hak akses melihat stok.',
          ),
          backgroundColor: AppColors.error,
        ),
      );
      return;
    }

    final StockChangeLog? lastLog = await StockChangeLogService.getLastLogForKelompok(group.kelompok);
    if (!mounted) return;

    final tambahanCtrl = TextEditingController();
    bool isSubmitting = false;

    final groupColor = _getGroupColor(group.kelompok);

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) {
          final int inputTambahan = int.tryParse(tambahanCtrl.text.trim()) ?? 0;
          final int estimatedSisa = group.sisaStock + inputTambahan;
          final int newStockAwal = group.stockAwal + inputTambahan;

          return Container(
            padding: EdgeInsets.only(
              left: AppSpacing.screenMargin,
              right: AppSpacing.screenMargin,
              top: AppSpacing.xl,
              bottom: MediaQuery.of(ctx).viewInsets.bottom + AppSpacing.xl,
            ),
            decoration: const BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
            ),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Center(
                    child: Container(
                      width: 40,
                      height: 4,
                      decoration: BoxDecoration(
                        color: Colors.grey.shade300,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: groupColor.withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Icon(
                          Icons.add_shopping_cart_rounded,
                          color: groupColor,
                          size: 26,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Tambah Stok Masuk: ${group.displayName}',
                              style: const TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w700,
                                color: AppColors.textPrimary,
                              ),
                            ),
                            Text(
                              'Restock Fisik [${group.kelompok}] • Tambah ke Sisa Berjalan',
                              style: const TextStyle(
                                fontSize: 12,
                                color: AppColors.textSecondary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),

                  // KARTU REKAMAN PENAMBAHAN SEBELUMNYA (RIWAYAT TERAKHIR)
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: lastLog != null ? const Color(0xFFF1F8E9) : Colors.grey.shade50,
                      borderRadius: BorderRadius.circular(AppRadius.card),
                      border: Border.all(
                        color: lastLog != null ? const Color(0xFF81C784) : Colors.grey.shade300,
                        width: 1.2,
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(
                              Icons.history_rounded,
                              size: 16,
                              color: lastLog != null ? const Color(0xFF2E7D32) : Colors.grey.shade600,
                            ),
                            const SizedBox(width: 6),
                            Text(
                              lastLog != null ? 'Catatan Rekaman Sebelumnya:' : 'Riwayat Stok Sebelumnya:',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                                color: lastLog != null ? const Color(0xFF2E7D32) : Colors.grey.shade700,
                              ),
                            ),
                            const Spacer(),
                            if (lastLog != null)
                              Text(
                                DateFormat('dd/MM HH:mm').format(lastLog.timestamp),
                                style: const TextStyle(fontSize: 11, color: AppColors.textSecondary),
                              ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        if (lastLog != null) ...[
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Text(
                                'Sisa sebelum ditambah: ${lastLog.sisaSebelum} ${lastLog.unitName}',
                                style: const TextStyle(fontSize: 11.5, color: AppColors.textPrimary),
                              ),
                              Text(
                                lastLog.tambahanQty >= 0
                                    ? '+${lastLog.tambahanQty} ${lastLog.unitName}'
                                    : '${lastLog.tambahanQty} ${lastLog.unitName}',
                                style: const TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.bold,
                                  color: Color(0xFF2E7D32),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 2),
                          Text(
                            'Sisa hasil penambahan: ${lastLog.sisaSesudah} ${lastLog.unitName} (oleh ${lastLog.userName})',
                            style: const TextStyle(fontSize: 11, color: AppColors.textSecondary),
                          ),
                        ] else ...[
                          Text(
                            'Belum ada catatan rekaman penambahan sebelumnya untuk ${group.displayName}.',
                            style: const TextStyle(
                              fontSize: 11.5,
                              color: AppColors.textSecondary,
                              fontStyle: FontStyle.italic,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),

                  const SizedBox(height: 10),
                  const Divider(),
                  const SizedBox(height: 10),

                  // Info Status Berjalan Saat Ini
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: AppColors.bgSecondary,
                      borderRadius: BorderRadius.circular(AppRadius.card),
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceAround,
                      children: [
                        _miniStat('Stok Awal Server', '${group.stockAwal}', group.unitName),
                        Container(width: 1, height: 32, color: Colors.grey.shade300),
                        _miniStat('Sudah Terjual', '${group.totalTerjual}', group.unitName),
                        Container(width: 1, height: 32, color: Colors.grey.shade300),
                        _miniStat('Sisa Fisik Saat Ini', '${group.sisaStock}', group.unitName),
                      ],
                    ),
                  ),
                  const SizedBox(height: 16),



                  const Text(
                    'Jumlah Tambahan Stok Masuk',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: AppColors.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 6),
                  TextField(
                    controller: tambahanCtrl,
                    keyboardType: TextInputType.number,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                    autofocus: true,
                    style: const TextStyle(
                      fontSize: 20,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 1.0,
                    ),
                    decoration: InputDecoration(
                      prefixIcon: const Icon(Icons.add_circle_outline, color: Colors.green),
                      prefixText: '+ ',
                      prefixStyle: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold, color: Colors.green),
                      suffixText: group.unitName,
                      suffixStyle: const TextStyle(fontWeight: FontWeight.w600),
                      hintText: 'Contoh: 50',
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(AppRadius.input),
                      ),
                    ),
                    onChanged: (_) {
                      setModalState(() {});
                    },
                  ),
                  const SizedBox(height: 10),

                  // Quick Buttons Tambah (+10, +25, +50, +100)
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      ...[10, 25, 50, 100].map((qty) {
                        return ActionChip(
                          avatar: const Icon(Icons.add, size: 15, color: AppColors.primary),
                          backgroundColor: Colors.blue.shade50,
                          label: Text(
                            '$qty ${group.unitName}',
                            style: const TextStyle(color: AppColors.primary, fontWeight: FontWeight.w700, fontSize: 12),
                          ),
                          onPressed: () {
                            setModalState(() {
                              final current = int.tryParse(tambahanCtrl.text.trim()) ?? 0;
                              tambahanCtrl.text = (current + qty).toString();
                            });
                          },
                        );
                      }),
                      if (tambahanCtrl.text.isNotEmpty)
                        ActionChip(
                          avatar: const Icon(Icons.clear, size: 14, color: Colors.red),
                          label: const Text('Reset', style: TextStyle(color: Colors.red, fontSize: 11)),
                          onPressed: () {
                            setModalState(() => tambahanCtrl.clear());
                          },
                        ),
                    ],
                  ),
                  const SizedBox(height: 16),

                  // Kalkulasi Interaktif & Transparan
                  Container(
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: inputTambahan > 0 ? Colors.green.shade50 : Colors.grey.shade50,
                      borderRadius: BorderRadius.circular(AppRadius.card),
                      border: Border.all(
                        color: inputTambahan > 0 ? Colors.green.shade300 : Colors.grey.shade300,
                        width: 1.2,
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(
                              inputTambahan > 0 ? Icons.check_circle_outline : Icons.calculate_outlined,
                              size: 18,
                              color: inputTambahan > 0 ? Colors.green.shade800 : Colors.grey.shade700,
                            ),
                            const SizedBox(width: 8),
                            Text(
                              'Hasil Perhitungan Sisa Stok:',
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w700,
                                color: inputTambahan > 0 ? Colors.green.shade900 : Colors.grey.shade800,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Text(
                              'Sisa Stok Berjalan Saat Ini',
                              style: TextStyle(fontSize: 12, color: Colors.grey.shade700),
                            ),
                            Text(
                              '${group.sisaStock} ${group.unitName}',
                              style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
                            ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Text(
                              'Tambahan Masuk Baru',
                              style: TextStyle(fontSize: 12, color: Colors.grey.shade700),
                            ),
                            Text(
                              '+$inputTambahan ${group.unitName}',
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w700,
                                color: inputTambahan > 0 ? Colors.green.shade800 : Colors.grey.shade600,
                              ),
                            ),
                          ],
                        ),
                        const Padding(
                          padding: EdgeInsets.symmetric(vertical: 6),
                          child: Divider(height: 1),
                        ),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            const Text(
                              'Sisa Stok Fisik Baru:',
                              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: AppColors.textPrimary),
                            ),
                            Text(
                              '$estimatedSisa ${group.unitName}',
                              style: TextStyle(
                                fontSize: 17,
                                fontWeight: FontWeight.w900,
                                color: inputTambahan > 0 ? Colors.green.shade800 : AppColors.textPrimary,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Text(
                          'ℹ️ Stok awal di server otomatis menjadi $newStockAwal ${group.unitName}. Barang yang sudah terjual (${group.totalTerjual} ${group.unitName}) tetap aman dan tidak akan memotong stok tambahan ini.',
                          style: TextStyle(
                            fontSize: 11,
                            color: Colors.grey.shade700,
                            height: 1.3,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 20),

                  // Tombol Simpan
                  SizedBox(
                    width: double.infinity,
                    height: 50,
                    child: ElevatedButton.icon(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: groupColor,
                        foregroundColor: Colors.white,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(AppRadius.button),
                        ),
                      ),
                      icon: isSubmitting
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(
                                color: Colors.white,
                                strokeWidth: 2,
                              ),
                            )
                          : const Icon(Icons.add_box_rounded),
                      label: Text(
                        isSubmitting
                            ? 'Menyimpan...'
                            : inputTambahan > 0
                                ? 'Tambah $inputTambahan ${group.unitName} ke Sisa Stok'
                                : 'Masukkan Jumlah Tambahan',
                        style: const TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      onPressed: isSubmitting || inputTambahan <= 0
                          ? null
                          : () async {
                              setModalState(() => isSubmitting = true);
                              try {
                                final res = await StockApiService.addStockMasuk(
                                  kelompok: group.kelompok,
                                  tambahanQty: inputTambahan,
                                  currentStockAwal: group.stockAwal,
                                );

                                // Catat riwayat log perubahan stok
                                await StockChangeLogService.addLog(
                                  StockChangeLog(
                                    id: 'LOG-${DateTime.now().millisecondsSinceEpoch}',
                                    timestamp: DateTime.now(),
                                    kelompok: group.kelompok,
                                    displayName: group.displayName,
                                    unitName: group.unitName,
                                    jenisAksi: 'TAMBAH_PASOKAN',
                                    stokAwalSebelum: group.stockAwal,
                                    tambahanQty: inputTambahan,
                                    stokAwalSesudah: newStockAwal,
                                    sisaSebelum: group.sisaStock,
                                    sisaSesudah: estimatedSisa,
                                    totalTerjualSaatIni: group.totalTerjual,
                                    userName: AuthService.currentUser?.name ?? 'Admin',
                                    keterangan: 'Penambahan stok fisik kasir',
                                  ),
                                );

                                if (ctx.mounted) Navigator.pop(ctx);
                                if (mounted) {
                                  final isOffline = res['is_offline'] == true;
                                  final msg = isOffline
                                      ? 'Pasokan +$inputTambahan ${group.unitName} berhasil dicatat di Cadangan Supabase (Server Offline). Otomatis sinkron saat server aktif.'
                                      : 'Berhasil menambah $inputTambahan ${group.unitName}! Sisa stok fisik ${group.displayName} kini menjadi $estimatedSisa ${group.unitName} (Berlaku untuk seluruh kasir).';

                                  ScaffoldMessenger.of(context).showSnackBar(
                                    SnackBar(
                                      content: Text(msg),
                                      backgroundColor: isOffline ? AppColors.backup : AppColors.lunas,
                                      duration: const Duration(seconds: 4),
                                    ),
                                  );
                                  _loadAllStockData();
                                }
                              } catch (e) {
                                setModalState(() => isSubmitting = false);
                                if (mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    SnackBar(
                                      content: Text('Gagal menambah stok: $e'),
                                      backgroundColor: AppColors.error,
                                    ),
                                  );
                                }
                              }
                            },
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  // ===========================================================================
  // MODAL & AKSI: SET STOK AWAL KELOMPOK (SHIFT BARU / RESET)
  // ===========================================================================
  Future<void> _openSetStockAwalDialog(StockGroup group) async {
    if (AuthService.currentUser?.canManageStock != true) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Akses Ditolak: User biasa hanya memiliki hak akses melihat stok.',
          ),
          backgroundColor: AppColors.error,
        ),
      );
      return;
    }

    final StockChangeLog? lastLog = await StockChangeLogService.getLastLogForKelompok(group.kelompok);
    if (!mounted) return;

    final stockCtrl = TextEditingController(text: group.stockAwal.toString());
    bool resetTerjual = false;
    bool isSubmitting = false;

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) {
          final int inputQty = int.tryParse(stockCtrl.text.trim()) ?? 0;
          final int simulatedSisa = resetTerjual
              ? inputQty
              : (inputQty - group.totalTerjual);

          return Container(
            padding: EdgeInsets.only(
              left: AppSpacing.screenMargin,
              right: AppSpacing.screenMargin,
              top: AppSpacing.xl,
              bottom: MediaQuery.of(ctx).viewInsets.bottom + AppSpacing.xl,
            ),
            decoration: const BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
            ),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Center(
                    child: Container(
                      width: 40,
                      height: 4,
                      decoration: BoxDecoration(
                        color: Colors.grey.shade300,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: _getGroupColor(group.kelompok).withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Icon(
                          _getGroupIcon(group.kelompok),
                          color: _getGroupColor(group.kelompok),
                          size: 26,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Set Stok Awal: ${group.displayName}',
                              style: const TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w700,
                                color: AppColors.textPrimary,
                              ),
                            ),
                            Text(
                              'Kelompok Komoditas Fisik [${group.kelompok}] • Pembukaan Shift',
                              style: const TextStyle(
                                fontSize: 12,
                                color: AppColors.textSecondary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),

                  // KARTU REKAMAN PERUBAHAN SEBELUMNYA
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: lastLog != null ? const Color(0xFFF1F8E9) : Colors.grey.shade50,
                      borderRadius: BorderRadius.circular(AppRadius.card),
                      border: Border.all(
                        color: lastLog != null ? const Color(0xFF81C784) : Colors.grey.shade300,
                        width: 1.2,
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(
                              Icons.history_rounded,
                              size: 16,
                              color: lastLog != null ? const Color(0xFF2E7D32) : Colors.grey.shade600,
                            ),
                            const SizedBox(width: 6),
                            Text(
                              lastLog != null ? 'Catatan Perubahan Terakhir:' : 'Riwayat Stok Sebelumnya:',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                                color: lastLog != null ? const Color(0xFF2E7D32) : Colors.grey.shade700,
                              ),
                            ),
                            const Spacer(),
                            if (lastLog != null)
                              Text(
                                DateFormat('dd/MM HH:mm').format(lastLog.timestamp),
                                style: const TextStyle(fontSize: 11, color: AppColors.textSecondary),
                              ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        if (lastLog != null) ...[
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Text(
                                'Stok Awal Sebelumnya: ${lastLog.stokAwalSebelum} ${lastLog.unitName}',
                                style: const TextStyle(fontSize: 11.5, color: AppColors.textPrimary),
                              ),
                              Text(
                                lastLog.jenisAksi == 'TAMBAH_PASOKAN'
                                    ? 'Pasokan: +${lastLog.tambahanQty} ${lastLog.unitName}'
                                    : 'Diset: ${lastLog.stokAwalSesudah} ${lastLog.unitName}',
                                style: const TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.bold,
                                  color: Color(0xFF2E7D32),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 2),
                          Text(
                            'Sisa Stok Sebelumnya: ${lastLog.sisaSebelum} ${lastLog.unitName} ➔ Menjadi: ${lastLog.sisaSesudah} ${lastLog.unitName}',
                            style: const TextStyle(fontSize: 11, color: AppColors.textSecondary),
                          ),
                        ] else ...[
                          Text(
                            'Belum ada catatan rekaman perubahan sebelumnya untuk ${group.displayName}.',
                            style: const TextStyle(
                              fontSize: 11.5,
                              color: AppColors.textSecondary,
                              fontStyle: FontStyle.italic,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),

                  const SizedBox(height: 10),
                  const Divider(),
                  const SizedBox(height: 10),

                  // Info Status Saat Ini
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: AppColors.bgSecondary,
                      borderRadius: BorderRadius.circular(AppRadius.card),
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceAround,
                      children: [
                        _miniStat('Stok Awal', '${group.stockAwal}', group.unitName),
                        Container(width: 1, height: 32, color: Colors.grey.shade300),
                        _miniStat('Terjual', '${group.totalTerjual}', group.unitName),
                        Container(width: 1, height: 32, color: Colors.grey.shade300),
                        _miniStat('Sisa Fisik', '${group.sisaStock}', group.unitName),
                      ],
                    ),
                  ),
                  const SizedBox(height: 14),

                  // Peringatan Pintar jika sudah ada penjualan berjalan
                  if (group.totalTerjual > 0) ...[
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: Colors.amber.shade50,
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: Colors.amber.shade300),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Icon(Icons.info_outline, size: 18, color: Colors.amber.shade900),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  'Hari ini sudah ada ${group.totalTerjual} ${group.unitName} terjual',
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w700,
                                    color: Colors.amber.shade900,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 4),
                          Text(
                            'Jika Anda hanya ingin menambah pasokan stok baru di tengah hari tanpa mengurangi sisa berjalan, gunakan form Tambah Stok Masuk.',
                            style: TextStyle(fontSize: 11.5, color: Colors.amber.shade900),
                          ),
                          const SizedBox(height: 8),
                          SizedBox(
                            width: double.infinity,
                            child: OutlinedButton.icon(
                              icon: const Icon(Icons.add_shopping_cart, size: 16),
                              label: const Text('Buka Form Tambah Stok Masuk'),
                              style: OutlinedButton.styleFrom(
                                foregroundColor: Colors.amber.shade900,
                                side: BorderSide(color: Colors.amber.shade400),
                                visualDensity: VisualDensity.compact,
                              ),
                              onPressed: () {
                                Navigator.pop(ctx);
                                _openTambahStockDialog(group);
                              },
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 14),
                  ],



                  const Text(
                    'Jumlah Kuota Stok Awal',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: AppColors.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 6),
                  TextField(
                    controller: stockCtrl,
                    keyboardType: TextInputType.number,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                    autofocus: true,
                    style: const TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 1.0,
                    ),
                    decoration: InputDecoration(
                      prefixIcon: const Icon(Icons.inventory_2_outlined),
                      suffixText: group.unitName,
                      suffixStyle: const TextStyle(fontWeight: FontWeight.w600),
                      hintText: 'Contoh: 100',
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(AppRadius.input),
                      ),
                    ),
                    onChanged: (_) => setModalState(() {}),
                  ),
                  const SizedBox(height: 12),

                  // Opsi Quick Buttons
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      ActionChip(
                        backgroundColor: Colors.blue.shade50,
                        avatar: const Icon(Icons.history_rounded, size: 16, color: Colors.blue),
                        label: Text(
                          'Sisa Hari Ini (${group.sisaStock} ${group.unitName})',
                          style: const TextStyle(color: Colors.blue, fontWeight: FontWeight.bold, fontSize: 12),
                        ),
                        onPressed: () {
                          setModalState(() {
                            final sisa = group.sisaStock < 0 ? 0 : group.sisaStock;
                            stockCtrl.text = sisa.toString();
                            resetTerjual = true;
                          });
                        },
                      ),
                      ...[50, 100, 150, 200].map((qty) {
                        return ActionChip(
                          label: Text('$qty ${group.unitName}'),
                          onPressed: () {
                            setModalState(() {
                              stockCtrl.text = qty.toString();
                            });
                          },
                        );
                      }),
                    ],
                  ),
                  const SizedBox(height: 16),

                  // Switch Reset Terjual
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: Colors.amber.shade50,
                      borderRadius: BorderRadius.circular(AppRadius.card),
                      border: Border.all(color: Colors.amber.shade300),
                    ),
                    child: Column(
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    'Reset Counter Penjualan ke 0?',
                                    style: TextStyle(
                                      fontSize: 13,
                                      fontWeight: FontWeight.w700,
                                      color: Colors.amber.shade900,
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    'Aktifkan saat pergantian shift atau hari baru agar hitungan terjual dimulai dari nol.',
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: Colors.amber.shade800,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            Switch(
                              value: resetTerjual,
                              activeColor: AppColors.primary,
                              onChanged: (val) {
                                setModalState(() => resetTerjual = val);
                              },
                            ),
                          ],
                        ),
                        const Divider(height: 16),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Text(
                              'Hasil Sisa Fisik:',
                              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: Colors.amber.shade900),
                            ),
                            Text(
                              '$simulatedSisa ${group.unitName} ${resetTerjual ? "(Terjual 0)" : "(Dipangkas ${group.totalTerjual})" }',
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.bold,
                                color: simulatedSisa >= 0 ? Colors.green.shade800 : Colors.red,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 20),

                  // Tombol Simpan
                  SizedBox(
                    width: double.infinity,
                    height: 50,
                    child: ElevatedButton.icon(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: AppColors.primary,
                        foregroundColor: Colors.white,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(AppRadius.button),
                        ),
                      ),
                      icon: isSubmitting
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(
                                color: Colors.white,
                                strokeWidth: 2,
                              ),
                            )
                          : const Icon(Icons.check_circle_outline),
                      label: Text(
                        isSubmitting ? 'Menyimpan...' : 'Simpan Kuota Stok Awal',
                        style: const TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      onPressed: isSubmitting
                          ? null
                          : () async {
                              final inputQty = int.tryParse(stockCtrl.text.trim());
                              if (inputQty == null || inputQty < 0) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(
                                    content: Text('Masukkan jumlah stok yang valid!'),
                                    backgroundColor: AppColors.error,
                                  ),
                                );
                                return;
                              }

                              setModalState(() => isSubmitting = true);
                              try {
                                final res = await StockApiService.setStockAwal(
                                  kelompok: group.kelompok,
                                  stockAwal: inputQty,
                                  resetTerjual: resetTerjual,
                                );

                                // Catat riwayat log perubahan stok
                                await StockChangeLogService.addLog(
                                  StockChangeLog(
                                    id: 'LOG-${DateTime.now().millisecondsSinceEpoch}',
                                    timestamp: DateTime.now(),
                                    kelompok: group.kelompok,
                                    displayName: group.displayName,
                                    unitName: group.unitName,
                                    jenisAksi: 'SET_STOK_AWAL',
                                    stokAwalSebelum: group.stockAwal,
                                    tambahanQty: inputQty - group.stockAwal,
                                    stokAwalSesudah: inputQty,
                                    sisaSebelum: group.sisaStock,
                                    sisaSesudah: simulatedSisa,
                                    totalTerjualSaatIni: resetTerjual ? 0 : group.totalTerjual,
                                    userName: AuthService.currentUser?.name ?? 'Admin',
                                    keterangan: resetTerjual ? 'Reset & set stok awal baru' : 'Set kuota stok awal baru',
                                  ),
                                );

                                if (ctx.mounted) Navigator.pop(ctx);
                                if (mounted) {
                                  final isOffline = res['is_offline'] == true;
                                  final msg = isOffline
                                      ? 'Stok awal ${group.displayName} diset ke $inputQty ${group.unitName} di Cadangan Supabase (Server Offline). Otomatis sinkron saat server aktif.'
                                      : 'Stok awal ${group.displayName} berhasil diset ke $inputQty ${group.unitName} (Berlaku untuk seluruh kasir)';

                                  ScaffoldMessenger.of(context).showSnackBar(
                                    SnackBar(
                                      content: Text(msg),
                                      backgroundColor: isOffline ? AppColors.backup : AppColors.lunas,
                                    ),
                                  );
                                  _loadAllStockData();
                                }
                              } catch (e) {
                                setModalState(() => isSubmitting = false);
                                if (mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    SnackBar(
                                      content: Text('Gagal menyimpan: $e'),
                                      backgroundColor: AppColors.error,
                                    ),
                                  );
                                }
                              }
                            },
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  // ===========================================================================
  // MODAL: RESET TERJUAL
  // ===========================================================================
  void _confirmResetTerjual({String? kelompok}) {
    if (AuthService.currentUser?.canManageStock != true) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Akses Ditolak: User biasa hanya memiliki hak akses melihat stok.'),
          backgroundColor: AppColors.error,
        ),
      );
      return;
    }

    final title = kelompok != null
        ? 'Reset Penjualan $kelompok'
        : 'Reset Seluruh Penjualan Hari Ini';
    final desc = kelompok != null
        ? 'Counter barang terjual untuk kelompok $kelompok akan kembali ke 0. Kuota sisa stok akan dihitung ulang.'
        : 'Seluruh counter barang terjual hari ini akan dikembalikan ke 0 untuk semua produk.';

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Row(
          children: [
            const Icon(Icons.warning_amber_rounded, color: Colors.orange, size: 28),
            const SizedBox(width: 8),
            Expanded(child: Text(title, style: const TextStyle(fontSize: 16))),
          ],
        ),
        content: Text(desc, style: const TextStyle(fontSize: 13)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Batal'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: AppColors.error,
              foregroundColor: Colors.white,
            ),
            onPressed: () async {
              Navigator.pop(ctx);
              try {
                await StockApiService.resetStockTerjual(
                  kelompok: kelompok,
                );
                if (mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('Counter terjual berhasil direset ke 0!'),
                      backgroundColor: AppColors.lunas,
                    ),
                  );
                  _loadAllStockData();
                }
              } catch (e) {
                if (mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text('Gagal reset: $e'),
                      backgroundColor: AppColors.error,
                    ),
                  );
                }
              }
            },
            child: const Text('Ya, Reset ke 0'),
          ),
        ],
      ),
    );
  }

  // ===========================================================================
  // MODAL: EDIT HARGA MASTER PRODUK
  // ===========================================================================
  void _openEditProductDialog(Item item) {
    if (AuthService.currentUser?.canManageStock != true) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Akses Ditolak: User biasa hanya memiliki hak akses melihat stok.'),
          backgroundColor: AppColors.error,
        ),
      );
      return;
    }

    final priceCtrl = TextEditingController(text: item.price.toInt().toString());
    final nameCtrl = TextEditingController(text: item.name);
    bool isSaving = false;

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          return AlertDialog(
            title: Row(
              children: [
                const Icon(Icons.edit_note, color: AppColors.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Edit Produk (${item.tyunit})',
                    style: const TextStyle(fontSize: 16),
                  ),
                ),
              ],
            ),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Nama Varian:', style: TextStyle(fontSize: 12, color: AppColors.textSecondary)),
                TextField(
                  controller: nameCtrl,
                  decoration: const InputDecoration(isDense: true),
                ),
                const SizedBox(height: 12),
                const Text('Harga Jual (Rp):', style: TextStyle(fontSize: 12, color: AppColors.textSecondary)),
                TextField(
                  controller: priceCtrl,
                  keyboardType: TextInputType.number,
                  inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                  decoration: const InputDecoration(isDense: true, prefixText: 'Rp '),
                ),
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: AppColors.bgSecondary,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Row(
                    children: [
                      const Icon(Icons.info_outline, size: 16, color: AppColors.textSecondary),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          'Kelompok: ${item.kelompok} • Sisa Kuota Fisik: ${item.sisaKuota}',
                          style: const TextStyle(fontSize: 11, color: AppColors.textSecondary),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Batal'),
              ),
              ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppColors.primary,
                  foregroundColor: Colors.white,
                ),
                onPressed: isSaving
                    ? null
                    : () async {
                        final rawPriceText = priceCtrl.text.trim();
                        final newPrice = rawPriceText.isEmpty ? 0 : (int.tryParse(rawPriceText) ?? 0);
                        final newName = nameCtrl.text.trim().isEmpty ? item.name : nameCtrl.text.trim();
                        setDialogState(() => isSaving = true);
                        try {
                          await StockApiService.updateMasterProduct(
                            tyunit: item.tyunit,
                            name: newName,
                            price: newPrice,
                          );

                          // Update data di memori secara langsung agar sinkron seketika
                          if (mounted) {
                            setState(() {
                              _allProducts = _allProducts.map((p) {
                                if (p.tyunit.toUpperCase() == item.tyunit.toUpperCase()) {
                                  return Item(
                                    tyunit: p.tyunit,
                                    name: newName,
                                    price: newPrice.toDouble(),
                                    stock: p.stock,
                                    kelompok: p.kelompok,
                                    kuota: p.kuota,
                                    terjual: p.terjual,
                                    sisaKuota: p.sisaKuota,
                                  );
                                }
                                return p;
                              }).toList();
                              _applyProductFilter();
                            });
                          }

                          if (ctx.mounted) Navigator.pop(ctx);
                          if (mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text('Varian ${item.tyunit} berhasil diperbarui (Harga: Rp $newPrice)!'),
                                backgroundColor: AppColors.lunas,
                              ),
                            );
                            _loadAllStockData();
                          }
                        } catch (e) {
                          setDialogState(() => isSaving = false);
                          if (mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(content: Text('Gagal edit: $e'), backgroundColor: AppColors.error),
                            );
                          }
                        }
                      },
                child: Text(isSaving ? 'Menyimpan...' : 'Simpan'),
              ),
            ],
          );
        },
      ),
    );
  }

  // ===========================================================================
  // MODAL: RIWAYAT PERUBAHAN & PENAMBAHAN STOK
  // ===========================================================================
  void _openStockChangeHistoryModal({String? initialKelompok}) {
    String selectedKelompok = initialKelompok ?? 'SEMUA';

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) {
          return Container(
            height: MediaQuery.of(ctx).size.height * 0.85,
            padding: const EdgeInsets.only(top: AppSpacing.lg),
            decoration: const BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Center(
                  child: Container(
                    width: 40,
                    height: 4,
                    decoration: BoxDecoration(
                      color: Colors.grey.shade300,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: AppSpacing.screenMargin),
                  child: Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.all(8),
                        decoration: BoxDecoration(
                          color: AppColors.primary.withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: const Icon(Icons.history_rounded, color: AppColors.primary, size: 22),
                      ),
                      const SizedBox(width: 10),
                      const Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Riwayat Perubahan Stok',
                              style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w700,
                                color: AppColors.textPrimary,
                              ),
                            ),
                            Text(
                              'Catatan penambahan, perubahan awal, dan sisa stok',
                              style: TextStyle(fontSize: 11.5, color: AppColors.textSecondary),
                            ),
                          ],
                        ),
                      ),
                      IconButton(
                        icon: const Icon(Icons.close),
                        onPressed: () => Navigator.pop(ctx),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 10),
                // Filter Kelompok Chips
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: AppSpacing.screenMargin),
                  child: Row(
                    children: [
                      ...['SEMUA', 'GALON', 'BOTOL_600', 'BOTOL_1500', 'GELAS'].map((k) {
                        final isSel = selectedKelompok == k;
                        final label = k == 'SEMUA'
                            ? 'Semua'
                            : k == 'GALON'
                                ? 'Galon 19L'
                                : k == 'BOTOL_600'
                                    ? 'Botol 600ml'
                                    : k == 'BOTOL_1500'
                                        ? 'Botol 1500ml'
                                        : 'Gelas 220ml';
                        return Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: ChoiceChip(
                            label: Text(label),
                            selected: isSel,
                            selectedColor: AppColors.primary,
                            labelStyle: TextStyle(
                              color: isSel ? Colors.white : AppColors.textPrimary,
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                            ),
                            onSelected: (_) {
                              setModalState(() => selectedKelompok = k);
                            },
                          ),
                        );
                      }),
                    ],
                  ),
                ),
                const Divider(),
                Expanded(
                  child: FutureBuilder<List<StockChangeLog>>(
                    future: StockChangeLogService.getLogs(kelompok: selectedKelompok),
                    builder: (context, snapshot) {
                      if (snapshot.connectionState == ConnectionState.waiting) {
                        return const Center(child: CircularProgressIndicator());
                      }
                      final logs = snapshot.data ?? [];
                      if (logs.isEmpty) {
                        return Center(
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Icon(Icons.inventory_2_outlined, size: 48, color: Colors.grey.shade400),
                              const SizedBox(height: 10),
                              Text(
                                'Belum ada riwayat perubahan stok${selectedKelompok != 'SEMUA' ? ' untuk $selectedKelompok' : ''}.',
                                style: const TextStyle(color: AppColors.textSecondary, fontSize: 13),
                              ),
                            ],
                          ),
                        );
                      }

                      return ListView.separated(
                        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.screenMargin, vertical: 8),
                        itemCount: logs.length,
                        separatorBuilder: (_, __) => const SizedBox(height: 10),
                        itemBuilder: (context, index) {
                          final log = logs[index];
                          final isTambah = log.jenisAksi == 'TAMBAH_PASOKAN';
                          final actionColor = isTambah ? const Color(0xFF0CA678) : Colors.blue.shade700;
                          final actionBg = isTambah ? const Color(0xFFE6FCF5) : Colors.blue.shade50;

                          return Container(
                            padding: const EdgeInsets.all(12),
                            decoration: BoxDecoration(
                              color: Colors.white,
                              borderRadius: BorderRadius.circular(AppRadius.card),
                              border: Border.all(color: Colors.grey.shade200),
                              boxShadow: [
                                BoxShadow(
                                  color: Colors.black.withValues(alpha: 0.03),
                                  blurRadius: 4,
                                  offset: const Offset(0, 2),
                                ),
                              ],
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                  children: [
                                    Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                                      decoration: BoxDecoration(
                                        color: actionBg,
                                        borderRadius: BorderRadius.circular(6),
                                      ),
                                      child: Text(
                                        isTambah ? 'TAMBAH PASOKAN' : 'SET STOK AWAL',
                                        style: TextStyle(
                                          fontSize: 10.5,
                                          fontWeight: FontWeight.w700,
                                          color: actionColor,
                                        ),
                                      ),
                                    ),
                                    Text(
                                      DateFormat('dd MMM yyyy, HH:mm').format(log.timestamp),
                                      style: const TextStyle(
                                        fontSize: 11,
                                        color: AppColors.textSecondary,
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 8),
                                Row(
                                  children: [
                                    Expanded(
                                      child: Text(
                                        log.displayName.isNotEmpty ? log.displayName : log.kelompok,
                                        style: const TextStyle(
                                          fontSize: 14,
                                          fontWeight: FontWeight.w700,
                                          color: AppColors.textPrimary,
                                        ),
                                      ),
                                    ),
                                    Text(
                                      log.tambahanQty >= 0
                                          ? '+${log.tambahanQty} ${log.unitName}'
                                          : '${log.tambahanQty} ${log.unitName}',
                                      style: TextStyle(
                                        fontSize: 14,
                                        fontWeight: FontWeight.w800,
                                        color: actionColor,
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 6),
                                Container(
                                  padding: const EdgeInsets.all(8),
                                  decoration: BoxDecoration(
                                    color: AppColors.bgSecondary,
                                    borderRadius: BorderRadius.circular(8),
                                  ),
                                  child: Row(
                                    mainAxisAlignment: MainAxisAlignment.spaceAround,
                                    children: [
                                      Column(
                                        crossAxisAlignment: CrossAxisAlignment.center,
                                        children: [
                                          const Text('Sisa Sebelumnya', style: TextStyle(fontSize: 10, color: AppColors.textSecondary)),
                                          const SizedBox(height: 2),
                                          Text('${log.sisaSebelum} ${log.unitName}', style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
                                        ],
                                      ),
                                      const Icon(Icons.arrow_forward, size: 14, color: AppColors.textSecondary),
                                      Column(
                                        crossAxisAlignment: CrossAxisAlignment.center,
                                        children: [
                                          const Text('Sisa Sesudah', style: TextStyle(fontSize: 10, color: AppColors.textSecondary)),
                                          const SizedBox(height: 2),
                                          Text('${log.sisaSesudah} ${log.unitName}', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: actionColor)),
                                        ],
                                      ),
                                      Container(width: 1, height: 24, color: Colors.grey.shade300),
                                      Column(
                                        crossAxisAlignment: CrossAxisAlignment.center,
                                        children: [
                                          const Text('Oleh', style: TextStyle(fontSize: 10, color: AppColors.textSecondary)),
                                          const SizedBox(height: 2),
                                          Text(log.userName, style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600)),
                                        ],
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          );
                        },
                      );
                    },
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  // ===========================================================================
  // BUILD UI UTAMA
  // ===========================================================================
  @override
  Widget build(BuildContext context) {
    final isAdmin = AuthService.currentUser?.isAdmin == true;

    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(isAdmin ? 'Manajemen Stok & Kuota' : 'Monitoring Penjualan & Produk'),
            Text(
              isAdmin
                  ? 'Stok Awal Fisik & Terjual per Varian'
                  : 'Stok Terjual Armada & Katalog Produk',
              style: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w400,
                color: AppColors.textSecondary,
              ),
            ),
          ],
        ),
        actions: [
          if (isAdmin)
            IconButton(
              icon: const Icon(Icons.analytics_outlined),
              tooltip: 'Monitoring Stok Masuk & Keluar',
              onPressed: () {
                Navigator.push(
                  context,
                  MaterialPageRoute(builder: (_) => const StockFlowReportPage()),
                );
              },
            ),
          IconButton(
            icon: const Icon(Icons.history_rounded),
            tooltip: 'Riwayat Perubahan Stok',
            onPressed: () => _openStockChangeHistoryModal(),
          ),
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: 'Refresh Stok',
            onPressed: _loadAllStockData,
          ),
        ],
        bottom: TabBar(
          controller: _tabController,
          labelColor: AppColors.primary,
          unselectedLabelColor: AppColors.textSecondary,
          indicatorColor: AppColors.primary,
          indicatorWeight: 3,
          tabs: isAdmin
              ? const [
                  Tab(icon: Icon(Icons.inventory_2_outlined, size: 20), text: 'Stok Awal'),
                  Tab(icon: Icon(Icons.point_of_sale_outlined, size: 20), text: 'Stok Terjual'),
                  Tab(icon: Icon(Icons.list_alt_outlined, size: 20), text: 'Master Produk'),
                ]
              : const [
                  Tab(icon: Icon(Icons.point_of_sale_outlined, size: 20), text: 'Stok Terjual'),
                  Tab(icon: Icon(Icons.list_alt_outlined, size: 20), text: 'Katalog Produk'),
                ],
        ),
      ),
      body: _isLoading
          ? const Center(child: CircularProgressIndicator())
          : Column(
              children: [
                if (_errorMessage != null)
                  Container(
                    width: double.infinity,
                    color: Colors.amber.shade100,
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                    child: Row(
                      children: [
                        Icon(Icons.info_outline, size: 16, color: Colors.amber.shade900),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            _errorMessage!,
                            style: TextStyle(fontSize: 12, color: Colors.amber.shade900),
                          ),
                        ),
                      ],
                    ),
                  ),
                Expanded(
                  child: TabBarView(
                    controller: _tabController,
                    children: isAdmin
                        ? [
                            _buildTabStokAwal(),
                            _buildTabStokTerjual(),
                            _buildTabMasterProduk(),
                          ]
                        : [
                            _buildTabStokTerjual(),
                            _buildTabMasterProduk(),
                          ],
                  ),
                ),
              ],
            ),
    );
  }

  // ===========================================================================
  // TAB 1: STOK AWAL (KUOTA KOMODITAS FISIK)
  // ===========================================================================
  Widget _buildTabStokAwal() {
    return RefreshIndicator(
      onRefresh: _loadAllStockData,
      child: ListView(
        padding: const EdgeInsets.all(AppSpacing.screenMargin),
        children: [
          // Header Status Kuota Komoditas Fisik Bersama (Shared Pool)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            decoration: BoxDecoration(
              color: Colors.blue.shade50,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: Colors.blue.shade200),
            ),
            child: Row(
              children: [
                Icon(Icons.inventory_2_rounded, size: 24, color: Colors.blue.shade800),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        AuthService.currentUser?.isAdmin == true
                            ? 'Stok Kuota Bersama (Shared Pool Seluruh Sales)'
                            : 'Stok Fisik Tersedia • Jatah Kuota Kasir',
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                          color: Colors.blue.shade900,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        AuthService.currentUser?.isAdmin == true
                            ? 'Stok yang diinput oleh Admin berlaku sebagai kuota bersama untuk semua Sales.'
                            : 'Stok diinput oleh Admin. Anda dapat memantau stok awal, penjualan, dan sisa fisik secara real-time.',
                        style: TextStyle(
                          fontSize: 11.5,
                          color: Colors.blue.shade800,
                          height: 1.3,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),

          // Banner Panduan Tambah vs Set Stok
          if (AuthService.currentUser?.canManageStock == true)
            Container(
              margin: const EdgeInsets.only(bottom: 14),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(
                color: Colors.green.shade50,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: Colors.green.shade200),
              ),
              child: Row(
                children: [
                  Icon(Icons.add_shopping_cart, color: Colors.green.shade800, size: 22),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      'Ada stok tambahan masuk dari gudang/pabrik? Gunakan tombol "+ Tambah Stok" agar sisa fisik bertambah langsung tanpa mengurangi barang terjual.',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: Colors.green.shade900,
                        fontWeight: FontWeight.w600,
                        height: 1.3,
                      ),
                    ),
                  ),
                ],
              ),
            ),

          // Tombol Khusus Admin: Monitoring Stok Masuk & Keluar
          if (AuthService.currentUser?.isAdmin == true)
            Container(
              margin: const EdgeInsets.only(bottom: 14),
              child: OutlinedButton.icon(
                onPressed: () {
                  Navigator.push(
                    context,
                    MaterialPageRoute(builder: (_) => const StockFlowReportPage()),
                  );
                },
                icon: const Icon(Icons.swap_vert_circle_outlined, size: 20, color: AppColors.primary),
                label: const Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      'Laporan Arus Stok Masuk & Keluar (Harian & Bulanan)',
                      style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12),
                    ),
                    Icon(Icons.arrow_forward_ios_rounded, size: 12),
                  ],
                ),
                style: OutlinedButton.styleFrom(
                  side: const BorderSide(color: AppColors.primary, width: 1.2),
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                ),
              ),
            ),

          // Banner Panduan Singkat Arsitektur Stok Baru
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: AppColors.primaryLight.withOpacity(0.5),
              borderRadius: BorderRadius.circular(AppRadius.card),
              border: Border.all(color: AppColors.primary.withOpacity(0.2)),
            ),
            child: Row(
              children: [
                const Icon(Icons.lightbulb_outline, color: AppColors.primary, size: 24),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'Sistem Kuota Komoditas Fisik',
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                          color: AppColors.primary,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        'Stok fisik diinput per kelompok komoditas (misal 100 galon). Penjualan seluruh varian harga galon otomatis memotong kuota fisik tersebut.',
                        style: TextStyle(
                          fontSize: 11.5,
                          color: AppColors.textPrimary.withOpacity(0.85),
                          height: 1.3,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),

          if (_stockGroups.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 40),
              child: Center(
                child: Text(
                  'Belum ada data kelompok komoditas di server.',
                  style: TextStyle(color: AppColors.textSecondary),
                ),
              ),
            )
          else
            ..._stockGroups.map((group) => _buildStockGroupCard(group)),
        ],
      ),
    );
  }

  Widget _buildStockGroupCard(StockGroup group) {
    final groupColor = _getGroupColor(group.kelompok);
    final iconData = _getGroupIcon(group.kelompok);
    final percent = group.persentaseTersedia;

    Color statusColor;
    String statusText;
    if (group.sisaStock <= 0) {
      statusColor = AppColors.error;
      statusText = 'HABIS';
    } else if (percent < 0.2) {
      statusColor = Colors.orange.shade800;
      statusText = 'MENIPIS';
    } else {
      statusColor = AppColors.lunas;
      statusText = 'AMAN';
    }

    return Card(
      margin: const EdgeInsets.only(bottom: 16),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: Colors.grey.shade200),
      ),
      elevation: 1.5,
      child: Column(
        children: [
          // Header Card
          Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Container(
                      padding: const EdgeInsets.all(9),
                      decoration: BoxDecoration(
                        color: groupColor.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Icon(iconData, color: groupColor, size: 24),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            group.displayName,
                            style: const TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w700,
                              color: AppColors.textPrimary,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '${group.kelompok} • ${group.jumlahProduk} Varian Harga',
                            style: const TextStyle(
                              fontSize: 11.5,
                              color: AppColors.textSecondary,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                      decoration: BoxDecoration(
                        color: statusColor.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(100),
                        border: Border.all(color: statusColor.withValues(alpha: 0.3)),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 6,
                            height: 6,
                            decoration: BoxDecoration(
                              color: statusColor,
                              shape: BoxShape.circle,
                            ),
                          ),
                          const SizedBox(width: 5),
                          Text(
                            statusText,
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w800,
                              color: statusColor,
                              letterSpacing: 0.4,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 16),

                // 3 Metrik Utama: Stok Awal | Terjual | Sisa
                Container(
                  padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 8),
                  decoration: BoxDecoration(
                    color: AppColors.bgSecondary,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: _stockMetricBox(
                          label: 'Stok Awal',
                          value: '${group.stockAwal}',
                          unit: group.unitName,
                          color: AppColors.textPrimary,
                        ),
                      ),
                      Container(width: 1, height: 36, color: Colors.grey.shade300),
                      Expanded(
                        child: _stockMetricBox(
                          label: 'Terjual',
                          value: '${group.totalTerjual}',
                          unit: group.unitName,
                          color: Colors.orange.shade800,
                        ),
                      ),
                      Container(width: 1, height: 36, color: Colors.grey.shade300),
                      Expanded(
                        child: _stockMetricBox(
                          label: 'Sisa Fisik',
                          value: '${group.sisaStock}',
                          unit: group.unitName,
                          color: statusColor,
                          isBold: true,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),

                // Progress Bar Persentase
                Row(
                  children: [
                    Expanded(
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(6),
                        child: LinearProgressIndicator(
                          value: percent,
                          backgroundColor: Colors.grey.shade200,
                          valueColor: AlwaysStoppedAnimation<Color>(statusColor),
                          minHeight: 8,
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Text(
                      '${(percent * 100).toInt()}% Tersedia',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        color: statusColor,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 14),

                // Tombol Aksi: Tambah Stok Masuk & Set Stok Awal (Khusus Admin / canManageStock)
                if (AuthService.currentUser?.canManageStock == true)
                  Row(
                    children: [
                      // Tombol 1: Tambah Stok Masuk (Primary / Restock)
                      Expanded(
                        flex: 6,
                        child: ElevatedButton.icon(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: groupColor,
                            foregroundColor: Colors.white,
                            padding: const EdgeInsets.symmetric(vertical: 12),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(10),
                            ),
                            elevation: 1,
                          ),
                          icon: const Icon(Icons.add_box_rounded, size: 18),
                          label: const Text(
                            '+ Tambah Stok',
                            style: TextStyle(
                              fontWeight: FontWeight.w700,
                              fontSize: 13,
                            ),
                          ),
                          onPressed: () => _openTambahStockDialog(group),
                        ),
                      ),
                      const SizedBox(width: 8),
                      // Tombol 2: Set Stok Awal (Shift Baru)
                      Expanded(
                        flex: 5,
                        child: OutlinedButton.icon(
                          style: OutlinedButton.styleFrom(
                            foregroundColor: groupColor,
                            side: BorderSide(
                              color: groupColor.withValues(alpha: 0.6),
                              width: 1.5,
                            ),
                            padding: const EdgeInsets.symmetric(vertical: 12),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(10),
                            ),
                          ),
                          icon: const Icon(Icons.tune_rounded, size: 17),
                          label: const Text(
                            'Set Stok Awal',
                            style: TextStyle(
                              fontWeight: FontWeight.w600,
                              fontSize: 12.5,
                            ),
                          ),
                          onPressed: () => _openSetStockAwalDialog(group),
                        ),
                      ),
                      const SizedBox(width: 6),
                      // Tombol Riwayat Khusus Komoditas Ini
                      IconButton(
                        icon: const Icon(Icons.history_rounded, size: 20),
                        tooltip: 'Riwayat ${group.displayName}',
                        style: IconButton.styleFrom(
                          backgroundColor: Colors.grey.shade100,
                          foregroundColor: AppColors.textSecondary,
                          padding: const EdgeInsets.all(10),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(10),
                            side: BorderSide(color: Colors.grey.shade300),
                          ),
                        ),
                        onPressed: () => _openStockChangeHistoryModal(initialKelompok: group.kelompok),
                      ),
                    ],
                  )
                else
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(
                        vertical: 11, horizontal: 14),
                    decoration: BoxDecoration(
                      color: Colors.grey.shade100,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: Colors.grey.shade300),
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(Icons.lock_outline,
                            size: 16, color: Colors.grey.shade600),
                        const SizedBox(width: 8),
                        Text(
                          'Akses Read-Only • Kuota Diatur Administrator',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: Colors.grey.shade700,
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),

          // Accordion / Rincian Varian Produk di Dalam Kelompok Ini
          if (group.rincianProduk.isNotEmpty) ...[
            const Divider(height: 1),
            Theme(
              data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
              child: ExpansionTile(
                title: Text(
                  'Lihat ${group.rincianProduk.length} Varian Harga & Penjualan',
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: AppColors.textPrimary,
                  ),
                ),
                children: [
                  Container(
                    color: AppColors.bgSecondary.withOpacity(0.5),
                    child: Column(
                      children: group.rincianProduk.map((v) {
                        final currencyFormat = NumberFormat.currency(
                          locale: 'id_ID',
                          symbol: 'Rp ',
                          decimalDigits: 0,
                        );
                        return ListTile(
                          dense: true,
                          leading: CircleAvatar(
                            radius: 14,
                            backgroundColor: groupColor.withOpacity(0.15),
                            child: Text(
                              v.tyunit.replaceAll('BV', ''),
                              style: TextStyle(
                                fontSize: 10,
                                fontWeight: FontWeight.w800,
                                color: groupColor,
                              ),
                            ),
                          ),
                          title: Text(
                            v.namaProduk,
                            style: const TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          subtitle: Text(
                            '${v.tyunit} • ${currencyFormat.format(v.harga)}',
                            style: const TextStyle(fontSize: 11),
                          ),
                          trailing: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                            decoration: BoxDecoration(
                              color: v.terjual > 0 ? Colors.green.shade50 : Colors.grey.shade100,
                              borderRadius: BorderRadius.circular(6),
                              border: Border.all(
                                color: v.terjual > 0 ? Colors.green.shade300 : Colors.grey.shade300,
                              ),
                            ),
                            child: Text(
                              'Terjual: ${v.terjual}',
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                                color: v.terjual > 0 ? Colors.green.shade800 : Colors.grey.shade600,
                              ),
                            ),
                          ),
                        );
                      }).toList(),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  // ===========================================================================
  // TAB 2: STOK TERJUAL (AKUMULASI PENJUALAN PER VARIAN)
  // ===========================================================================
  Widget _buildTabStokTerjual() {
    final currencyFormat = NumberFormat.currency(locale: 'id_ID', symbol: 'Rp ', decimalDigits: 0);
    final totalTerjualSemua = _terjualData['total_terjual_keseluruhan'] ?? 0;
    final List items = (_terjualData['items'] as List?) ?? [];

    final filteredItems = _selectedTerjualKelompok == 'ALL'
        ? items
        : items.where((i) => i['kelompok'] == _selectedTerjualKelompok).toList();

    return RefreshIndicator(
      onRefresh: _loadAllStockData,
      child: ListView(
        padding: const EdgeInsets.all(AppSpacing.screenMargin),
        children: [
          // Banner Total Terjual Hari Ini
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              gradient: const LinearGradient(
                colors: [Color(0xFF1E88E5), Color(0xFF1565C0)],
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
              ),
              borderRadius: BorderRadius.circular(AppRadius.card),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      AuthService.currentUser?.isAdmin == true
                          ? 'Total Terjual Semua Sales Hari Ini'
                          : 'Total Terjual Saya (${AuthService.currentUser?.name ?? "Sales"})',
                      style: const TextStyle(color: Colors.white70, fontSize: 13),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '$totalTerjualSemua Unit',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 24,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      AuthService.currentUser?.isAdmin == true
                          ? 'Akumulasi seluruh penjualan kasir'
                          : 'Data penjualan transaksi armada Anda',
                      style: const TextStyle(color: Colors.white60, fontSize: 11),
                    ),
                  ],
                ),
                if (AuthService.currentUser?.canManageStock == true)
                  OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.white,
                      side: const BorderSide(color: Colors.white70),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10)),
                    ),
                    icon: const Icon(Icons.restart_alt, size: 18),
                    label: const Text('Reset Hari Ini'),
                    onPressed: () => _confirmResetTerjual(),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 16),

          // Filter Tab Kelompok
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                _filterChip('Semua Komoditas', 'ALL'),
                _filterChip('Galon', 'GALON'),
                _filterChip('Botol 600ml', 'BOTOL_600'),
                _filterChip('Botol 1.5L', 'BOTOL_1500'),
                _filterChip('Gelas', 'GELAS'),
              ],
            ),
          ),
          const SizedBox(height: 12),

          // Daftar Produk Terjual
          if (filteredItems.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 40),
              child: Center(
                child: Text('Belum ada data barang terjual.', style: TextStyle(color: AppColors.textSecondary)),
              ),
            )
          else
            ...filteredItems.map((item) {
              final terjual = item['terjual'] ?? 0;
              final harga = item['harga'] ?? 0;
              final omzet = terjual * harga;
              final kelompok = item['kelompok'] ?? '';
              final color = _getGroupColor(kelompok);

              return Card(
                margin: const EdgeInsets.only(bottom: 8),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                child: ListTile(
                  leading: CircleAvatar(
                    backgroundColor: color.withOpacity(0.12),
                    child: Text(
                      item['tyunit']?.toString().replaceAll('BV', '') ?? '',
                      style: TextStyle(color: color, fontWeight: FontWeight.bold),
                    ),
                  ),
                  title: Text(
                    item['nama_produk']?.toString() ?? '',
                    style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13.5),
                  ),
                  subtitle: Text(
                    '${item['tyunit']} • ${currencyFormat.format(harga)} / unit',
                    style: const TextStyle(fontSize: 11.5),
                  ),
                  trailing: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Text(
                        '$terjual terjual',
                        style: TextStyle(
                          fontWeight: FontWeight.w800,
                          fontSize: 14,
                          color: terjual > 0 ? Colors.green.shade800 : AppColors.textSecondary,
                        ),
                      ),
                      if (terjual > 0)
                        Text(
                          currencyFormat.format(omzet),
                          style: TextStyle(fontSize: 11, color: Colors.grey.shade600),
                        ),
                    ],
                  ),
                ),
              );
            }),
        ],
      ),
    );
  }

  Widget _filterChip(String label, String code) {
    final isSelected = _selectedTerjualKelompok == code;
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: ChoiceChip(
        label: Text(label),
        selected: isSelected,
        selectedColor: AppColors.primary,
        labelStyle: TextStyle(
          color: isSelected ? Colors.white : AppColors.textPrimary,
          fontWeight: isSelected ? FontWeight.w700 : FontWeight.w500,
          fontSize: 12,
        ),
        onSelected: (val) {
          if (val) setState(() => _selectedTerjualKelompok = code);
        },
      ),
    );
  }

  // ===========================================================================
  // TAB 3: MASTER 13 PRODUK
  // ===========================================================================
  Widget _buildTabMasterProduk() {
    final currencyFormat = NumberFormat.currency(locale: 'id_ID', symbol: 'Rp ', decimalDigits: 0);

    return Column(
      children: [
        // Search Bar
        Padding(
          padding: const EdgeInsets.all(AppSpacing.screenMargin),
          child: TextField(
            controller: _searchCtrl,
            decoration: InputDecoration(
              hintText: 'Cari produk atau kode unit (misal: BV01, Galon)...',
              prefixIcon: const Icon(Icons.search),
              suffixIcon: _searchCtrl.text.isNotEmpty
                  ? IconButton(
                      icon: const Icon(Icons.clear),
                      onPressed: () {
                        _searchCtrl.clear();
                        _applyProductFilter();
                      },
                    )
                  : null,
              contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
            ),
          ),
        ),

        // List Produk
        Expanded(
          child: RefreshIndicator(
            onRefresh: _loadAllStockData,
            child: ListView.separated(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.screenMargin),
              itemCount: _filteredProducts.length,
              separatorBuilder: (_, __) => const SizedBox(height: 8),
              itemBuilder: (ctx, idx) {
                final item = _filteredProducts[idx];
                final color = _getGroupColor(item.kelompok);

                return Card(
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                  elevation: 1,
                  child: ListTile(
                    leading: CircleAvatar(
                      backgroundColor: color.withOpacity(0.12),
                      child: Text(
                        item.tyunit.replaceAll('BV', ''),
                        style: TextStyle(color: color, fontWeight: FontWeight.bold),
                      ),
                    ),
                    title: Text(
                      item.name,
                      style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13.5),
                    ),
                    subtitle: Text(
                      (AuthService.currentUser?.isAdmin == true)
                          ? '${item.tyunit} • Kelompok: ${item.kelompok}\nSisa Kuota: ${item.sisaKuota} | Terjual: ${item.terjual}'
                          : '${item.tyunit} • Kelompok: ${item.kelompok}\nTerjual: ${item.terjual} unit',
                      style: const TextStyle(fontSize: 11.5, height: 1.3),
                    ),
                    trailing: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Text(
                          currencyFormat.format(item.price),
                          style: const TextStyle(
                            fontWeight: FontWeight.w700,
                            fontSize: 13.5,
                            color: AppColors.primary,
                          ),
                        ),
                        if (AuthService.currentUser?.canManageStock == true) ...[
                          const SizedBox(height: 2),
                          InkWell(
                            onTap: () => _openEditProductDialog(item),
                            child: const Text(
                              'Edit Harga',
                              style: TextStyle(
                                fontSize: 11,
                                color: Colors.blue,
                                fontWeight: FontWeight.w600,
                                decoration: TextDecoration.underline,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    onTap: AuthService.currentUser?.canManageStock == true
                        ? () => _openEditProductDialog(item)
                        : null,
                  ),
                );
              },
            ),
          ),
        ),
      ],
    );
  }

  // ===========================================================================
  // HELPER WIDGETS & COLORS
  // ===========================================================================
  Widget _stockMetricBox({
    required String label,
    required String value,
    required String unit,
    required Color color,
    bool isBold = false,
  }) {
    return Column(
      children: [
        Text(
          label,
          style: const TextStyle(fontSize: 11, color: AppColors.textSecondary),
        ),
        const SizedBox(height: 2),
        RichText(
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          text: TextSpan(
            text: value,
            style: TextStyle(
              fontSize: 17,
              fontWeight: isBold ? FontWeight.w900 : FontWeight.w700,
              color: color,
            ),
            children: [
              TextSpan(
                text: ' $unit',
                style: const TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w500,
                  color: AppColors.textSecondary,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _miniStat(String label, String value, String unit) {
    return Column(
      children: [
        Text(label, style: const TextStyle(fontSize: 10, color: AppColors.textSecondary)),
        const SizedBox(height: 2),
        Text('$value $unit', style: const TextStyle(fontSize: 13, fontWeight: FontWeight.bold)),
      ],
    );
  }

  Color _getGroupColor(String kelompok) {
    switch (kelompok.toUpperCase()) {
      case 'GALON':
        return const Color(0xFF0288D1); // Light Blue / Cyan Ocean
      case 'BOTOL_600':
        return const Color(0xFF00897B); // Teal
      case 'BOTOL_1500':
        return const Color(0xFF5E35B1); // Deep Purple
      case 'GELAS':
        return const Color(0xFFE65100); // Amber / Deep Orange
      default:
        return AppColors.primary;
    }
  }

  IconData _getGroupIcon(String kelompok) {
    switch (kelompok.toUpperCase()) {
      case 'GALON':
        return Icons.water_drop_outlined;
      case 'BOTOL_600':
        return Icons.local_drink_outlined;
      case 'BOTOL_1500':
        return Icons.wine_bar_outlined;
      case 'GELAS':
        return Icons.crop_square_outlined;
      default:
        return Icons.inventory_2_outlined;
    }
  }
}
