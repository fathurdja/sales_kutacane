import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:intl/intl.dart';
import 'package:kasir_kutacane/config/api_config.dart';
import 'package:kasir_kutacane/models/transaction.dart';
import 'package:kasir_kutacane/models/user_model.dart';
import 'package:kasir_kutacane/pages/customer_report_page.dart';
import 'package:kasir_kutacane/pages/pelunasan_page.dart';
import 'package:kasir_kutacane/pages/stock_flow_report_page.dart';
import 'package:kasir_kutacane/pages/transactionDetail.dart';
import 'package:kasir_kutacane/services/auth_service.dart';
import 'package:kasir_kutacane/services/offline_sync_service.dart';
import 'package:kasir_kutacane/services/pelunasan_history_service.dart';
import 'package:kasir_kutacane/services/printAll.dart';
import 'package:kasir_kutacane/services/supabase_sync_service.dart';
import 'package:kasir_kutacane/theme/app_theme.dart';
import 'package:kasir_kutacane/widgets/app_widgets.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart';
import 'package:share_plus/share_plus.dart';

/// Ringkasan kuantitas dan produk terjual per Sales untuk pengecekan fisik/armada
class SalesProductSummary {
  final int? userId;
  final String salesName;
  int galonQty;
  int galonBonus;
  int botol600Qty;
  int botol600Bonus;
  int botol1500Qty;
  int botol1500Bonus;
  int gelasQty;
  int gelasBonus;
  int lainnyaQty;
  int lainnyaBonus;
  int totalNota;
  double totalNominal;
  final Map<String, int> itemQuantities;
  final Map<String, int> itemBonuses;

  SalesProductSummary({
    required this.userId,
    required this.salesName,
    this.galonQty = 0,
    this.galonBonus = 0,
    this.botol600Qty = 0,
    this.botol600Bonus = 0,
    this.botol1500Qty = 0,
    this.botol1500Bonus = 0,
    this.gelasQty = 0,
    this.gelasBonus = 0,
    this.lainnyaQty = 0,
    this.lainnyaBonus = 0,
    this.totalNota = 0,
    this.totalNominal = 0.0,
    Map<String, int>? itemQuantities,
    Map<String, int>? itemBonuses,
  })  : itemQuantities = itemQuantities ?? {},
        itemBonuses = itemBonuses ?? {};

  int get totalQty =>
      galonQty + botol600Qty + botol1500Qty + gelasQty + lainnyaQty;
  int get totalBonus =>
      galonBonus + botol600Bonus + botol1500Bonus + gelasBonus + lainnyaBonus;
}

/// Ringkasan lengkap riwayat transaksi & item yang dibeli per Pelanggan
class CustomerProductRecap {
  final String customerName;
  final String alamat;
  final List<Transaction> transactions;
  int totalNota;
  int notaBon;
  int notaLunas;
  int notaQris;
  int totalQty;
  int totalBonus;
  double totalOmzet;
  double totalBon;
  double totalLunas;
  final Map<String, int> itemQuantities;
  final Map<String, int> itemBonuses;

  CustomerProductRecap({
    required this.customerName,
    this.alamat = '',
    List<Transaction>? transactions,
    this.totalNota = 0,
    this.notaBon = 0,
    this.notaLunas = 0,
    this.notaQris = 0,
    this.totalQty = 0,
    this.totalBonus = 0,
    this.totalOmzet = 0.0,
    this.totalBon = 0.0,
    this.totalLunas = 0.0,
    Map<String, int>? itemQuantities,
    Map<String, int>? itemBonuses,
  })  : transactions = transactions ?? [],
        itemQuantities = itemQuantities ?? {},
        itemBonuses = itemBonuses ?? {};

  DateTime? get latestDate =>
      transactions.isEmpty ? null : transactions.first.date;

  bool get hasBon => notaBon > 0 || totalBon > 0;
}

class DailyReportCustomerRecapHelper {
  /// Mengelompokkan daftar transaksi menjadi rekap per pelanggan lengkap dengan rincian per transaksi.
  /// [statusFilter]: `'SEMUA'`, `'ADA_BON'` (pelanggan yang punya nota BON, tampil semua notanya),
  /// `'BON_ONLY'` (hanya transaksi BON), `'LUNAS_ONLY'` (hanya transaksi lunas/QRIS).
  static List<CustomerProductRecap> buildCustomerRecaps(
    List<Transaction> transactions, {
    String searchQuery = '',
    String statusFilter = 'SEMUA',
  }) {
    final Map<String, List<Transaction>> groupedRaw = {};
    final Map<String, String> displayNameMap = {};
    final Map<String, String> addressMap = {};

    for (final trx in transactions) {
      final rawCust = trx.customerName.trim();
      final displayCust = rawCust.isNotEmpty ? rawCust : 'Pelanggan Umum';
      final key = displayCust.toLowerCase();

      groupedRaw.putIfAbsent(key, () => []).add(trx);
      displayNameMap.putIfAbsent(key, () => displayCust);
      if (trx.alamat.trim().isNotEmpty && !addressMap.containsKey(key)) {
        addressMap[key] = trx.alamat.trim();
      }
    }

    final query = searchQuery.trim().toLowerCase();
    final List<CustomerProductRecap> result = [];

    for (final entry in groupedRaw.entries) {
      final key = entry.key;
      final customerName = displayNameMap[key]!;
      final alamat = addressMap[key] ?? '';
      final allCustTrx = List<Transaction>.from(entry.value)
        ..sort((a, b) => b.date.compareTo(a.date));

      if (query.isNotEmpty) {
        final nameMatch = customerName.toLowerCase().contains(query);
        final addrMatch = alamat.toLowerCase().contains(query);
        final idMatch = allCustTrx
            .any((t) => t.id_transaksi.toLowerCase().contains(query));
        if (!nameMatch && !addrMatch && !idMatch) continue;
      }

      if (statusFilter == 'ADA_BON' && !allCustTrx.any((t) => t.isBon)) {
        continue;
      }

      final List<Transaction> selectedTrx;
      if (statusFilter == 'BON_ONLY') {
        selectedTrx = allCustTrx.where((t) => t.isBon).toList();
      } else if (statusFilter == 'LUNAS_ONLY') {
        selectedTrx = allCustTrx.where((t) => !t.isBon).toList();
      } else {
        selectedTrx = allCustTrx;
      }

      if (selectedTrx.isEmpty) continue;

      final recap = CustomerProductRecap(
        customerName: customerName,
        alamat: alamat,
        transactions: selectedTrx,
      );

      for (final trx in selectedTrx) {
        recap.totalNota += 1;
        recap.totalOmzet += trx.total;
        if (trx.isBon) {
          recap.notaBon += 1;
          recap.totalBon += trx.total;
        } else {
          recap.totalLunas += trx.total;
          if (trx.isQris) {
            recap.notaQris += 1;
          } else {
            recap.notaLunas += 1;
          }
        }

        for (final item in trx.items) {
          final qty = item.quantity;
          final bonus = item.bonus;
          recap.totalQty += qty;
          recap.totalBonus += bonus;

          final itemName = item.name.trim().isNotEmpty
              ? item.name.trim()
              : (item.tyunit?.trim().isNotEmpty == true ? item.tyunit! : 'Item');
          recap.itemQuantities[itemName] =
              (recap.itemQuantities[itemName] ?? 0) + qty;
          if (bonus > 0) {
            recap.itemBonuses[itemName] =
                (recap.itemBonuses[itemName] ?? 0) + bonus;
          }
        }
      }

      result.add(recap);
    }

    result.sort((a, b) {
      final dateA = a.latestDate;
      final dateB = b.latestDate;
      if (dateA != null && dateB != null) {
        final cmp = dateB.compareTo(dateA);
        if (cmp != 0) return cmp;
      }
      return b.totalOmzet.compareTo(a.totalOmzet);
    });

    return result;
  }
}

class DailyReportDetailPage extends StatefulWidget {
  final DateTime selectedDate;

  const DailyReportDetailPage({super.key, required this.selectedDate});

  @override
  State<DailyReportDetailPage> createState() => _DailyReportDetailPageState();
}

class _DailyReportDetailPageState extends State<DailyReportDetailPage> {
  late DateTime _currentDate;
  bool _isAllDates = false;
  bool _loading = true;
  List<Transaction> _allTransactions = [];
  List<Transaction> _filteredTransactions = [];
  String _statusFilter = 'SEMUA'; // 'SEMUA', 'LUNAS', 'QRIS', 'BON', 'ALL_BON'
  UserModel? _currentUser;
  List<UserModel> _salesUsers = [];
  int? _selectedSalesUserId;
  final Set<String> _expandedSales = {};
  int _activeReportTab = 0; // 0: Harian & Sales, 1: Rekap Pelanggan
  final TextEditingController _customerSearchCtrl = TextEditingController();
  String _customerStatusFilter = 'SEMUA'; // 'SEMUA', 'ADA_BON', 'BON_ONLY', 'LUNAS_ONLY'
  bool _customerAllDates = true;
  final Set<String> _expandedCustomers = {};

  bool get _isAdmin => _currentUser?.isUserAdmin ?? false;

  @override
  void initState() {
    super.initState();
    _currentDate = widget.selectedDate;
    _loadCurrentUser();
    _fetchTransactions();
  }

  @override
  void dispose() {
    _customerSearchCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadCurrentUser() async {
    final user = await AuthService.getCurrentUser();
    if (!mounted) return;
    setState(() {
      _currentUser = user;
      // Item 4: Tutup Laporan All Time untuk sales, batasi ke hari ini
      if (user != null && !user.isUserAdmin) {
        _isAllDates = false;
        _currentDate = DateTime.now();
        _applyDateFilter();
      }
    });

    if (user != null && user.isUserAdmin) {
      try {
        final users = await AuthService.fetchUsers();
        if (!mounted) return;
        setState(() => _salesUsers = users);
      } catch (e) {
        debugPrint('Error fetching sales users in daily report: $e');
      }
    }
  }

  Future<void> _fetchTransactions() async {
    setState(() => _loading = true);
    final currentUser = _currentUser ?? await AuthService.getCurrentUser();
    final isAdmin = currentUser?.isUserAdmin ?? false;
    try {
      final headers = await AuthService.getAuthHeaders();
      final url = ApiConfig.transaksiUri;
      final response = await http
          .get(url, headers: headers)
          .timeout(const Duration(seconds: 8));

      List<Transaction> loaded = [];

      if (response.statusCode == 200) {
        final List<dynamic> data = json.decode(response.body);
        loaded = data
            .map<Transaction>(
              (json) => Transaction.fromJson(json as Map<String, dynamic>),
            )
            .toList();
      } else {
        throw Exception("Server error (${response.statusCode})");
      }

      if (!isAdmin && currentUser != null) {
        loaded = OfflineSyncService.filterTransactionsForUser(
          loaded,
          currentUser,
          currentUserOnly: true,
        );
      }

      // Sinkronkan status pelunasan dengan PelunasanHistoryService
      final historyMap = await PelunasanHistoryService.loadHistory();
      for (final t in loaded) {
        if (historyMap.containsKey(t.id_transaksi)) {
          final rec = historyMap[t.id_transaksi]!;
          t.status = 'BON LUNAS';
          t.tanggalPelunasan = rec.tanggalPelunasan;
        } else if (t.status.toUpperCase() == 'LUNAS' && t.tanggalPelunasan == null) {
          t.tanggalPelunasan = t.date;
        }
      }

      // Gabungkan juga dengan transaksi offline lokal milik user aktif
      final pending = await OfflineSyncService.getPendingTransactions(
        currentUserOnly: !isAdmin,
        filterUser: !isAdmin ? currentUser : null,
      );
      for (final p in pending) {
        if (!loaded.any((t) => OfflineSyncService.isSameTransaction(t, p))) {
          p.isOffline = true;
          loaded.insert(0, p);
        }
      }

      // Khusus Admin: ikut tampilkan nota Supabase Sales yang belum tersinkron dari HP sales masing-masing
      if (isAdmin) {
        try {
          final sbList = await SupabaseSyncService.fetchTransactionsFromSupabase(
            currentUserOnly: false,
          );
          for (final sup in sbList) {
            if (!loaded.any((t) => OfflineSyncService.isSameTransaction(t, sup))) {
              loaded.insert(0, sup);
            }
          }
        } catch (_) {}
      }

      if (!mounted) return;
      setState(() {
        _allTransactions = loaded;
        _applyDateFilter();
        _loading = false;
      });
    } catch (e) {
      debugPrint("Gagal memuat transaksi utama ($e), mencoba cadangan Supabase/offline...");
      try {
        final loaded = await SupabaseSyncService.fetchTransactionsFromSupabase(
          currentUserOnly: !isAdmin,
        );

        final historyMap = await PelunasanHistoryService.loadHistory();
        for (final t in loaded) {
          if (historyMap.containsKey(t.id_transaksi)) {
            final rec = historyMap[t.id_transaksi]!;
            t.status = 'BON LUNAS';
            t.tanggalPelunasan = rec.tanggalPelunasan;
          } else if (t.status.toUpperCase() == 'LUNAS' && t.tanggalPelunasan == null) {
            t.tanggalPelunasan = t.date;
          }
        }

        final pending = await OfflineSyncService.getPendingTransactions(
          currentUserOnly: !isAdmin,
          filterUser: !isAdmin ? currentUser : null,
        );
        for (final p in pending) {
          if (!loaded.any((t) => OfflineSyncService.isSameTransaction(t, p))) {
            p.isOffline = true;
            loaded.insert(0, p);
          }
        }

        if (!mounted) return;
        setState(() {
          _allTransactions = loaded;
          _applyDateFilter();
          _loading = false;
        });
      } catch (err) {
        if (!mounted) return;
        setState(() => _loading = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text("Gagal memuat transaksi: $e"),
            backgroundColor: AppColors.error,
          ),
        );
      }
    }
  }

  void _applyDateFilter() {
    // Item 4: Jika sales, kunci selalu ke tanggal hari ini (All Time ditutup) & pastikan terisolasi
    if (!_isAdmin) {
      _isAllDates = false;
      final now = DateTime.now();
      final todayStr = DateFormat('yyyy-MM-dd').format(now);
      final userScoped = (_currentUser != null)
          ? OfflineSyncService.filterTransactionsForUser(
              _allTransactions,
              _currentUser,
              currentUserOnly: true,
            )
          : _allTransactions;
      _filteredTransactions = userScoped.where((trx) {
        return DateFormat('yyyy-MM-dd').format(trx.date) == todayStr;
      }).toList()
        ..sort((a, b) => b.date.compareTo(a.date));
      return;
    }

    List<Transaction> list;
    if (_isAllDates) {
      list = List.from(_allTransactions);
    } else {
      final dateStr = DateFormat('yyyy-MM-dd').format(_currentDate);
      list = _allTransactions.where((trx) {
        return DateFormat('yyyy-MM-dd').format(trx.date) == dateStr;
      }).toList();
    }

    // Filter Sales jika dipilih oleh Admin
    if (_selectedSalesUserId != null) {
      list = list.where((trx) => trx.userId == _selectedSalesUserId).toList();
    }

    _filteredTransactions = list..sort((a, b) => b.date.compareTo(a.date));
  }

  void _onDateSelected(DateTime date) {
    if (!_isAdmin) return;
    setState(() {
      _isAllDates = false;
      _currentDate = date;
      _statusFilter = 'SEMUA';
      _applyDateFilter();
    });
  }

  Future<void> _pickArbitraryDate() async {
    if (!_isAdmin) return;
    final picked = await showDatePicker(
      context: context,
      initialDate: _currentDate,
      firstDate: DateTime(2020),
      lastDate: DateTime(2100),
    );
    if (picked != null) {
      _onDateSelected(picked);
    }
  }

  /// Menghitung akumulasi kuantitas produk terjual per Sales
  List<SalesProductSummary> _calculateSalesProductSummaries(
      List<Transaction> transactions) {
    final Map<String, SalesProductSummary> map = {};

    for (final trx in transactions) {
      final key = trx.userId != null
          ? 'user_${trx.userId}'
          : (trx.userName?.trim().isNotEmpty == true
              ? trx.userName!.trim()
              : 'Admin / Kasir');

      String name = trx.userName ?? '';
      if (name.isEmpty && trx.userId != null) {
        final found = _salesUsers.where((u) => u.id == trx.userId).firstOrNull;
        name = found?.name ?? 'Sales #${trx.userId}';
      }
      if (name.isEmpty) {
        name = 'Admin / Kasir';
      }

      final summary = map.putIfAbsent(
        key,
        () => SalesProductSummary(
          userId: trx.userId,
          salesName: name,
        ),
      );

      summary.totalNota += 1;
      summary.totalNominal += trx.total;

      for (final item in trx.items) {
        final kelompok = StockFlowReportPage.resolveCommodityKelompok(
          tyunit: item.tyunit,
          itemName: item.name,
        );

        final qty = item.quantity;
        final bonus = item.bonus;

        switch (kelompok) {
          case 'GALON':
            summary.galonQty += qty;
            summary.galonBonus += bonus;
            break;
          case 'BOTOL_600':
            summary.botol600Qty += qty;
            summary.botol600Bonus += bonus;
            break;
          case 'BOTOL_1500':
            summary.botol1500Qty += qty;
            summary.botol1500Bonus += bonus;
            break;
          case 'GELAS':
            summary.gelasQty += qty;
            summary.gelasBonus += bonus;
            break;
          default:
            summary.lainnyaQty += qty;
            summary.lainnyaBonus += bonus;
            break;
        }

        final itemName =
            item.name.trim().isNotEmpty ? item.name.trim() : 'Item';
        summary.itemQuantities[itemName] =
            (summary.itemQuantities[itemName] ?? 0) + qty;
        if (bonus > 0) {
          summary.itemBonuses[itemName] =
              (summary.itemBonuses[itemName] ?? 0) + bonus;
        }
      }
    }

    final list = map.values.toList();
    list.sort((a, b) => b.totalQty.compareTo(a.totalQty));
    return list;
  }

  List<Transaction> get _lunasTransactions =>
      _filteredTransactions.where((t) => t.status.toUpperCase() == 'LUNAS').toList();

  List<Transaction> get _bonLunasTransactions =>
      _filteredTransactions.where((t) => t.isBonLunas).toList();

  List<Transaction> get _qrisTransactions =>
      _filteredTransactions.where((t) => t.status.toUpperCase() == 'QRIS').toList();

  List<Transaction> get _bonTransactions =>
      _filteredTransactions.where((t) => t.status.toUpperCase() == 'BON').toList();

  /// Seluruh transaksi BON yang belum lunas di seluruh sistem (Monitoring Bon)
  List<Transaction> get _allActiveBonTransactions =>
      _allTransactions.where((t) => t.status.toUpperCase() == 'BON').toList();

  double get _omzetLunas =>
      _lunasTransactions.fold(0.0, (sum, trx) => sum + trx.total);

  double get _omzetBonLunas =>
      _bonLunasTransactions.fold(0.0, (sum, trx) => sum + trx.total);

  double get _omzetQris =>
      _qrisTransactions.fold(0.0, (sum, trx) => sum + trx.total);

  double get _omzetBon =>
      _bonTransactions.fold(0.0, (sum, trx) => sum + trx.total);

  double get _totalPiutangBonBerjalan =>
      _allActiveBonTransactions.fold(0.0, (sum, trx) => sum + trx.total);

  double get _totalKeseluruhan =>
      _filteredTransactions.fold(0.0, (sum, trx) => sum + trx.total);

  List<Transaction> get _displayedTransactions {
    if (_statusFilter == 'LUNAS') {
      return _lunasTransactions;
    } else if (_statusFilter == 'BON_LUNAS') {
      return _bonLunasTransactions;
    } else if (_statusFilter == 'QRIS') {
      return _qrisTransactions;
    } else if (_statusFilter == 'BON') {
      return _bonTransactions;
    } else if (_statusFilter == 'ALL_BON') {
      return _allActiveBonTransactions;
    }
    return _filteredTransactions;
  }

  Future<pw.Document> generateDailyReport(
    List<Transaction> transactions,
    DateTime date, {
    bool isAllDates = false,
  }) async {
    final pdf = pw.Document();
    final currencyFormat = NumberFormat.currency(locale: 'id_ID', symbol: 'Rp ');

    final lunasList = transactions.where((t) => t.status.toUpperCase() == 'LUNAS').toList();
    final bonLunasList = transactions.where((t) => t.isBonLunas).toList();
    final qrisList = transactions.where((t) => t.status.toUpperCase() == 'QRIS').toList();
    final bonList = transactions.where((t) => t.status.toUpperCase() == 'BON').toList();
    final totalLunas = lunasList.fold(0.0, (sum, trx) => sum + trx.total);
    final totalBonLunas = bonLunasList.fold(0.0, (sum, trx) => sum + trx.total);
    final totalQris = qrisList.fold(0.0, (sum, trx) => sum + trx.total);
    final totalBon = bonList.fold(0.0, (sum, trx) => sum + trx.total);
    final totalDaily = transactions.fold(0.0, (sum, trx) => sum + trx.total);

    final salesSummaries = _calculateSalesProductSummaries(transactions);
    int pdfTotalGalon = 0;
    int pdfTotalGalonBonus = 0;
    int pdfTotalBotol600 = 0;
    int pdfTotalBotol600Bonus = 0;
    int pdfTotalBotol1500 = 0;
    int pdfTotalBotol1500Bonus = 0;
    int pdfTotalGelas = 0;
    int pdfTotalGelasBonus = 0;
    int pdfTotalAllQty = 0;
    int pdfTotalAllBonus = 0;
    double pdfTotalAllNominal = 0.0;

    for (final s in salesSummaries) {
      pdfTotalGalon += s.galonQty;
      pdfTotalGalonBonus += s.galonBonus;
      pdfTotalBotol600 += s.botol600Qty;
      pdfTotalBotol600Bonus += s.botol600Bonus;
      pdfTotalBotol1500 += s.botol1500Qty;
      pdfTotalBotol1500Bonus += s.botol1500Bonus;
      pdfTotalGelas += s.gelasQty;
      pdfTotalGelasBonus += s.gelasBonus;
      pdfTotalAllQty += s.totalQty;
      pdfTotalAllBonus += s.totalBonus;
      pdfTotalAllNominal += s.totalNominal;
    }

    pdf.addPage(
      pw.MultiPage(
        pageFormat: PdfPageFormat.a4,
        margin: const pw.EdgeInsets.all(32),
        header: (context) {
          return pw.Column(
            crossAxisAlignment: pw.CrossAxisAlignment.start,
            children: [
              pw.Text(
                isAllDates
                    ? "LAPORAN REKAPITULASI TRANSAKSI (SEMUA TANGGAL)"
                    : "LAPORAN HARIAN TRANSAKSI",
                style: pw.TextStyle(fontSize: 18, fontWeight: pw.FontWeight.bold),
              ),
              pw.Text("Kencana Cahaya Amanah"),
              pw.Text(isAllDates
                  ? "Periode: Semua Tanggal"
                  : "Tanggal: ${DateFormat('dd MMMM yyyy').format(date)}"),
              pw.Divider(thickness: 1),
              pw.SizedBox(height: 8),
            ],
          );
        },
        build: (context) {
          return [
            // KOTAK RINGKASAN OMZET LUNAS, BON LUNAS, QRIS & PIUTANG BON
            pw.Container(
              margin: const pw.EdgeInsets.only(bottom: 14),
              padding: const pw.EdgeInsets.all(10),
              decoration: pw.BoxDecoration(
                color: PdfColors.grey100,
                borderRadius: pw.BorderRadius.circular(6),
                border: pw.Border.all(color: PdfColors.grey300),
              ),
              child: pw.Column(
                crossAxisAlignment: pw.CrossAxisAlignment.start,
                children: [
                  pw.Text(
                    "RINGKASAN OMZET & PIUTANG",
                    style: pw.TextStyle(fontSize: 10, fontWeight: pw.FontWeight.bold, color: PdfColors.grey800),
                  ),
                  pw.SizedBox(height: 6),
                  pw.Row(
                    mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                    children: [
                      pw.Text("• Omzet Lunas (Tunai) [${lunasList.length} Nota]:", style: const pw.TextStyle(fontSize: 10, color: PdfColors.green900)),
                      pw.Text(currencyFormat.format(totalLunas), style: pw.TextStyle(fontSize: 10, fontWeight: pw.FontWeight.bold, color: PdfColors.green900)),
                    ],
                  ),
                  pw.SizedBox(height: 3),
                  pw.Row(
                    mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                    children: [
                      pw.Text("• Pelunasan Bon (BON LUNAS) [${bonLunasList.length} Nota]:", style: const pw.TextStyle(fontSize: 10, color: PdfColors.teal900)),
                      pw.Text(currencyFormat.format(totalBonLunas), style: pw.TextStyle(fontSize: 10, fontWeight: pw.FontWeight.bold, color: PdfColors.teal900)),
                    ],
                  ),
                  pw.SizedBox(height: 3),
                  pw.Row(
                    mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                    children: [
                      pw.Text("• Omzet QRIS [${qrisList.length} Nota]:", style: const pw.TextStyle(fontSize: 10, color: PdfColors.blue900)),
                      pw.Text(currencyFormat.format(totalQris), style: pw.TextStyle(fontSize: 10, fontWeight: pw.FontWeight.bold, color: PdfColors.blue900)),
                    ],
                  ),
                  pw.SizedBox(height: 3),
                  pw.Row(
                    mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                    children: [
                      pw.Text("• Piutang Bon (${isAllDates ? 'Semua Tanggal' : 'Tanggal Ini'}) [${bonList.length} Nota]:", style: const pw.TextStyle(fontSize: 10, color: PdfColors.orange900)),
                      pw.Text(currencyFormat.format(totalBon), style: pw.TextStyle(fontSize: 10, fontWeight: pw.FontWeight.bold, color: PdfColors.orange900)),
                    ],
                  ),
                  if (!isAllDates && _allActiveBonTransactions.isNotEmpty) ...[
                    pw.SizedBox(height: 3),
                    pw.Row(
                      mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                      children: [
                        pw.Text("• Total Piutang Bon Berjalan (Monitoring Bon) [${_allActiveBonTransactions.length} Nota]:", style: const pw.TextStyle(fontSize: 10, color: PdfColors.amber900)),
                        pw.Text(currencyFormat.format(_totalPiutangBonBerjalan), style: pw.TextStyle(fontSize: 10, fontWeight: pw.FontWeight.bold, color: PdfColors.amber900)),
                      ],
                    ),
                  ],
                  pw.Divider(thickness: 0.5, color: PdfColors.grey400),
                  pw.Row(
                    mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                    children: [
                      pw.Text("TOTAL KESELURUHAN OMZET [${transactions.length} Nota]:", style: pw.TextStyle(fontSize: 11, fontWeight: pw.FontWeight.bold)),
                      pw.Text(currencyFormat.format(totalDaily), style: pw.TextStyle(fontSize: 11, fontWeight: pw.FontWeight.bold, color: PdfColors.blue800)),
                    ],
                  ),
                ],
              ),
            ),

            // KOTAK REKAP PRODUK TERJUAL PER SALES (CEK FISIK & ARMADA)
            if (salesSummaries.isNotEmpty) ...[
              pw.Container(
                margin: const pw.EdgeInsets.only(bottom: 14),
                padding: const pw.EdgeInsets.all(10),
                decoration: pw.BoxDecoration(
                  color: PdfColors.white,
                  borderRadius: pw.BorderRadius.circular(6),
                  border: pw.Border.all(color: PdfColors.grey300),
                ),
                child: pw.Column(
                  crossAxisAlignment: pw.CrossAxisAlignment.start,
                  children: [
                    pw.Row(
                      mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                      children: [
                        pw.Text(
                          "REKAP PRODUK TERJUAL PER SALES (CEK FISIK ARMADA)",
                          style: pw.TextStyle(
                            fontSize: 10,
                            fontWeight: pw.FontWeight.bold,
                            color: PdfColors.blueGrey800,
                          ),
                        ),
                        pw.Text(
                          "Total: $pdfTotalAllQty Unit/Dus${pdfTotalAllBonus > 0 ? ' (+$pdfTotalAllBonus bns)' : ''}",
                          style: pw.TextStyle(
                            fontSize: 9,
                            fontWeight: pw.FontWeight.bold,
                            color: PdfColors.blueGrey800,
                          ),
                        ),
                      ],
                    ),
                    pw.SizedBox(height: 6),
                    pw.TableHelper.fromTextArray(
                      headers: [
                        'Sales',
                        'Galon',
                        'Botol 600',
                        'Botol 1,5L',
                        'Gelas',
                        'Total Qty',
                        'Total Omzet',
                      ],
                      data: [
                        ...salesSummaries.map((s) => [
                          s.salesName,
                          "${s.galonQty}${s.galonBonus > 0 ? ' (+${s.galonBonus})' : ''}",
                          "${s.botol600Qty}${s.botol600Bonus > 0 ? ' (+${s.botol600Bonus})' : ''}",
                          "${s.botol1500Qty}${s.botol1500Bonus > 0 ? ' (+${s.botol1500Bonus})' : ''}",
                          "${s.gelasQty}${s.gelasBonus > 0 ? ' (+${s.gelasBonus})' : ''}",
                          "${s.totalQty}${s.totalBonus > 0 ? ' (+${s.totalBonus})' : ''}",
                          currencyFormat.format(s.totalNominal),
                        ]),
                        [
                          'TOTAL SEMUA',
                          pdfTotalGalonBonus > 0
                              ? '$pdfTotalGalon (+$pdfTotalGalonBonus)'
                              : '$pdfTotalGalon',
                          pdfTotalBotol600Bonus > 0
                              ? '$pdfTotalBotol600 (+$pdfTotalBotol600Bonus)'
                              : '$pdfTotalBotol600',
                          pdfTotalBotol1500Bonus > 0
                              ? '$pdfTotalBotol1500 (+$pdfTotalBotol1500Bonus)'
                              : '$pdfTotalBotol1500',
                          pdfTotalGelasBonus > 0
                              ? '$pdfTotalGelas (+$pdfTotalGelasBonus)'
                              : '$pdfTotalGelas',
                          pdfTotalAllBonus > 0
                              ? '$pdfTotalAllQty (+$pdfTotalAllBonus)'
                              : '$pdfTotalAllQty',
                          currencyFormat.format(pdfTotalAllNominal),
                        ],
                      ],
                      headerStyle: pw.TextStyle(
                        fontSize: 8.5,
                        fontWeight: pw.FontWeight.bold,
                        color: PdfColors.white,
                      ),
                      headerDecoration: const pw.BoxDecoration(color: PdfColors.blueGrey700),
                      cellStyle: const pw.TextStyle(fontSize: 8),
                      cellAlignment: pw.Alignment.centerLeft,
                      cellAlignments: {
                        1: pw.Alignment.centerRight,
                        2: pw.Alignment.centerRight,
                        3: pw.Alignment.centerRight,
                        4: pw.Alignment.centerRight,
                        5: pw.Alignment.centerRight,
                        6: pw.Alignment.centerRight,
                      },
                      border: pw.TableBorder.all(color: PdfColors.grey300, width: 0.5),
                      cellPadding: const pw.EdgeInsets.symmetric(horizontal: 5, vertical: 3.5),
                    ),
                  ],
                ),
              ),
            ],

            ...transactions.map(
              (trx) => pw.Container(
                margin: const pw.EdgeInsets.only(bottom: 8),
                padding: const pw.EdgeInsets.all(8),
                decoration: pw.BoxDecoration(
                  border: pw.Border.all(color: PdfColors.grey300),
                  borderRadius: pw.BorderRadius.circular(6),
                ),
                child: pw.Column(
                  crossAxisAlignment: pw.CrossAxisAlignment.start,
                  children: [
                    pw.Row(
                      mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                      children: [
                        pw.Text(
                          "${trx.id_transaksi} • ${trx.customerName}",
                          style: pw.TextStyle(fontWeight: pw.FontWeight.bold),
                        ),
                        pw.Text(
                          "${trx.status == 'LUNAS' ? 'LUNAS' : 'BON'} - ${currencyFormat.format(trx.total)}",
                          style: pw.TextStyle(
                            fontWeight: pw.FontWeight.bold,
                            color: trx.status == 'LUNAS' ? PdfColors.green800 : PdfColors.orange800,
                          ),
                        ),
                      ],
                    ),
                    pw.SizedBox(height: 4),
                    ...trx.items.map(
                      (item) => pw.Row(
                        mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                        children: [
                          pw.Text("  • ${item.name} (${item.quantity}x + ${item.bonus} bonus)"),
                          pw.Text(currencyFormat.format(item.subtotal)),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
            pw.SizedBox(height: 12),
            pw.Align(
              alignment: pw.Alignment.centerRight,
              child: pw.Text(
                "TOTAL KESELURUHAN: ${currencyFormat.format(totalDaily)}",
                style: pw.TextStyle(fontSize: 14, fontWeight: pw.FontWeight.bold),
              ),
            ),
          ];
        },
      ),
    );

    return pdf;
  }

  Future<void> _exportPdf() async {
    final exportList = _displayedTransactions;
    if (exportList.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text("Tidak ada transaksi untuk diekspor")),
      );
      return;
    }

    try {
      final pdf = await generateDailyReport(
        exportList,
        _currentDate,
        isAllDates: _isAllDates || _statusFilter == 'ALL_BON',
      );
      final fileName = _statusFilter == 'ALL_BON'
          ? 'laporan_piutang_bon_${DateFormat('yyyyMMdd').format(DateTime.now())}.pdf'
          : (_isAllDates
              ? 'laporan_semua_tanggal_${DateFormat('yyyyMMdd').format(DateTime.now())}.pdf'
              : 'laporan_${DateFormat('yyyyMMdd').format(_currentDate)}.pdf');
      final output = await getTemporaryDirectory();
      final file = File('${output.path}/$fileName');
      final bytes = await pdf.save();
      await file.writeAsBytes(bytes);

      try {
        await Share.shareXFiles(
          [XFile(file.path, mimeType: 'application/pdf', name: fileName)],
          text: _statusFilter == 'ALL_BON'
              ? 'Laporan Piutang Bon (Monitoring Bon)'
              : (_isAllDates
                  ? 'Laporan transaksi semua tanggal'
                  : 'Laporan harian tanggal ${DateFormat('dd-MM-yyyy').format(_currentDate)}'),
        );
      } catch (shareErr) {
        debugPrint("ShareXFiles laporan gagal ($shareErr), fallback ke Printing.sharePdf...");
        await Printing.sharePdf(bytes: bytes, filename: fileName);
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text("Gagal export PDF: $e"), backgroundColor: AppColors.error),
      );
    }
  }

  Future<void> _exportCsv() async {
    final exportList = _displayedTransactions;
    if (exportList.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text("Tidak ada transaksi untuk diarsipkan")),
      );
      return;
    }

    try {
      final dir = await getApplicationDocumentsDirectory();
      final folder = Directory("${dir.path}/arsip");
      if (!(await folder.exists())) {
        await folder.create(recursive: true);
      }

      final fileName = _statusFilter == 'ALL_BON'
          ? "laporan_piutang_bon_${DateFormat('yyyyMMdd').format(DateTime.now())}.csv"
          : (_isAllDates
              ? "laporan_semua_tanggal_${DateFormat('yyyyMMdd').format(DateTime.now())}.csv"
              : "laporan_${DateFormat('yyyyMMdd').format(_currentDate)}.csv");
      final file = File("${folder.path}/$fileName");

      final buffer = StringBuffer();
      buffer.writeln("Tanggal,ID Transaksi,Konsumen,Alamat,Status,Total Nota,Barang,Qty,Bonus,Harga,Subtotal");

      for (var trx in exportList) {
        final trxDate = DateFormat('yyyy-MM-dd HH:mm').format(trx.date);
        for (var item in trx.items) {
          buffer.writeln(
            '"$trxDate","${trx.id_transaksi}","${trx.customerName}","${trx.alamat}","${trx.status}",${trx.total},"${item.name}",${item.quantity},${item.bonus},${item.price},${item.subtotal}',
          );
        }
      }
      buffer.writeln("");
      buffer.writeln("RINGKASAN OMZET & PIUTANG,,,,,,,,,");
      buffer.writeln("TOTAL OMZET LUNAS,,,,,$_omzetLunas,(${_lunasTransactions.length} Nota Lunas)");
      buffer.writeln("TOTAL PELUNASAN BON (BON LUNAS),,,,,$_omzetBonLunas,(${_bonLunasTransactions.length} Nota Bon Lunas)");
      buffer.writeln("TOTAL OMZET QRIS,,,,,$_omzetQris,(${_qrisTransactions.length} Nota QRIS)");
      buffer.writeln("TOTAL PIUTANG BON (TANGGAL INI),,,,,$_omzetBon,(${_bonTransactions.length} Nota Bon)");
      buffer.writeln("TOTAL PIUTANG BON BERJALAN (MONITORING BON),,,,,$_totalPiutangBonBerjalan,(${_allActiveBonTransactions.length} Nota Bon Aktif)");
      buffer.writeln("TOTAL KESELURUHAN OMZET,,,,,$_totalKeseluruhan,(${_filteredTransactions.length} Total Nota)");

      final csvSalesSummaries = _calculateSalesProductSummaries(exportList);
      if (csvSalesSummaries.isNotEmpty) {
        buffer.writeln("");
        buffer.writeln("REKAP PRODUK TERJUAL PER SALES (FISIK & ARMADA),,,,,,,,,");
        buffer.writeln("Sales,Galon,Bonus Galon,Botol 600,Bonus 600,Botol 1.5L,Bonus 1.5L,Gelas,Bonus Gelas,Total Qty,Total Nota,Total Omzet");
        for (final s in csvSalesSummaries) {
          buffer.writeln(
            '"${s.salesName}",${s.galonQty},${s.galonBonus},${s.botol600Qty},${s.botol600Bonus},${s.botol1500Qty},${s.botol1500Bonus},${s.gelasQty},${s.gelasBonus},${s.totalQty},${s.totalNota},${s.totalNominal}',
          );
        }
      }

      await file.writeAsString(buffer.toString());

      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text("Laporan berhasil disimpan di arsip: $fileName")),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text("Gagal arsip CSV: $e"), backgroundColor: AppColors.error),
      );
    }
  }

  Future<void> _printAllStruk() async {
    final listToPrint = _displayedTransactions;
    final count = listToPrint.length;
    if (count == 0) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text("Tidak ada transaksi untuk dicetak.")),
      );
      return;
    }

    final targetDesc = _statusFilter == 'ALL_BON'
        ? 'Semua Piutang Bon (${_allActiveBonTransactions.length} Nota)'
        : (_isAllDates
            ? 'Semua Tanggal ($count Nota)'
            : 'tanggal ${DateFormat('dd MMMM yyyy').format(_currentDate)}');

    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Cetak Semua Struk?'),
        content: Text(
          'Anda akan mencetak $count struk transaksi secara berurutan untuk $targetDesc. '
          'Pastikan printer Bluetooth siap dan kertas cukup.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Batal'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text('Cetak $count Struk'),
          ),
        ],
      ),
    );

    if (confirm != true || !mounted) return;

    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => PrintBluetoothAll(allTransactions: listToPrint),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final currencyFormat = NumberFormat.currency(locale: 'id_ID', symbol: 'Rp ');

    return Scaffold(
      appBar: AppBar(
        title: Text(!_isAdmin
            ? 'Laporan Hari Ini'
            : (_isAllDates ? 'Laporan (Semua Tanggal)' : 'Laporan Harian')),
        actions: [
          if (_isAdmin) ...[
            IconButton(
              icon: const Icon(Icons.people_alt_outlined, color: Colors.purple),
              tooltip: 'Laporan Bon Pelanggan (Admin)',
              onPressed: () {
                Navigator.push(
                  context,
                  MaterialPageRoute(builder: (_) => const CustomerReportPage()),
                ).then((_) => _fetchTransactions());
              },
            ),
            if (_allActiveBonTransactions.isNotEmpty)
              IconButton(
                icon: const Icon(Icons.pending_actions_rounded, color: AppColors.bon),
                tooltip: 'Monitoring Bon (${_allActiveBonTransactions.length} Nota)',
                onPressed: () {
                  Navigator.push(
                    context,
                    MaterialPageRoute(builder: (_) => const PelunasanPage()),
                  ).then((_) => _fetchTransactions());
                },
              ),
            IconButton(
              icon: const Icon(Icons.calendar_month_outlined),
              tooltip: 'Pilih Tanggal',
              onPressed: _pickArbitraryDate,
            ),
          ],
        ],
      ),
      body: RefreshIndicator(
        onRefresh: _fetchTransactions,
        color: AppColors.primary,
        child: Column(
          children: [
            // HORIZONTAL DATE STRIP ATAU BANNER HARI INI
            if (_isAdmin)
              _buildHorizontalDateStrip()
            else
              Container(
                margin: const EdgeInsets.fromLTRB(AppSpacing.screenMargin, 10, AppSpacing.screenMargin, 0),
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                decoration: BoxDecoration(
                  color: AppColors.primary.withOpacity(0.08),
                  borderRadius: BorderRadius.circular(AppRadius.card),
                  border: Border.all(color: AppColors.primary.withOpacity(0.2)),
                ),
                child: Row(
                  children: [
                    const Icon(Icons.today_rounded, size: 20, color: AppColors.primary),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            'Laporan Hari Ini (Khusus Sales)',
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w700,
                              color: AppColors.primary,
                            ),
                          ),
                          Text(
                            DateFormat('EEEE, dd MMMM yyyy', 'id_ID').format(DateTime.now()),
                            style: const TextStyle(
                              fontSize: 11.5,
                              color: AppColors.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: AppColors.primary,
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: const Text(
                        'Hari Ini',
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ],
                ),
              ),

            // Filter Sales Khusus Admin
            if (_isAdmin && _salesUsers.isNotEmpty)
              Container(
                margin: const EdgeInsets.fromLTRB(AppSpacing.screenMargin, 8, AppSpacing.screenMargin, 4),
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      const Text(
                        'Sales: ',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: AppColors.textSecondary,
                        ),
                      ),
                      ChoiceChip(
                        label: const Text('Semua Sales'),
                        selected: _selectedSalesUserId == null,
                        onSelected: (_) {
                          setState(() {
                            _selectedSalesUserId = null;
                            _applyDateFilter();
                          });
                        },
                      ),
                      const SizedBox(width: 6),
                      ..._salesUsers.where((u) => !u.isAdmin).map((u) {
                        return Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: ChoiceChip(
                            label: Text(u.name),
                            selected: _selectedSalesUserId == u.id,
                            onSelected: (_) {
                              setState(() {
                                _selectedSalesUserId = u.id;
                                _applyDateFilter();
                              });
                            },
                          ),
                        );
                      }),
                    ],
                  ),
                ),
              ),

            // Tab Switcher: Harian & Sales vs Rekap Pelanggan
            Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.screenMargin,
                8,
                AppSpacing.screenMargin,
                4,
              ),
              child: Container(
                padding: const EdgeInsets.all(4),
                decoration: BoxDecoration(
                  color: AppColors.surface,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: AppColors.surfaceBorder),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: InkWell(
                        borderRadius: BorderRadius.circular(9),
                        onTap: () => setState(() => _activeReportTab = 0),
                        child: Container(
                          padding: const EdgeInsets.symmetric(vertical: 9),
                          decoration: BoxDecoration(
                            color: _activeReportTab == 0
                                ? AppColors.primary
                                : Colors.transparent,
                            borderRadius: BorderRadius.circular(9),
                          ),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Icon(
                                Icons.assessment_outlined,
                                size: 16,
                                color: _activeReportTab == 0
                                    ? Colors.white
                                    : AppColors.textSecondary,
                              ),
                              const SizedBox(width: 6),
                              Text(
                                'Harian & Sales',
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w700,
                                  color: _activeReportTab == 0
                                      ? Colors.white
                                      : AppColors.textSecondary,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    Expanded(
                      child: InkWell(
                        borderRadius: BorderRadius.circular(9),
                        onTap: () => setState(() => _activeReportTab = 1),
                        child: Container(
                          padding: const EdgeInsets.symmetric(vertical: 9),
                          decoration: BoxDecoration(
                            color: _activeReportTab == 1
                                ? AppColors.primary
                                : Colors.transparent,
                            borderRadius: BorderRadius.circular(9),
                          ),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Icon(
                                Icons.person_search_outlined,
                                size: 16,
                                color: _activeReportTab == 1
                                    ? Colors.white
                                    : AppColors.textSecondary,
                              ),
                              const SizedBox(width: 6),
                              Text(
                                'Per Pelanggan',
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w700,
                                  color: _activeReportTab == 1
                                      ? Colors.white
                                      : AppColors.textSecondary,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),

            Expanded(
              child: _loading
                  ? const SkeletonList(count: 4)
                  : (_activeReportTab == 1
                      ? _buildCustomerRecapTab(currencyFormat)
                      : ListView(
                      padding: const EdgeInsets.all(AppSpacing.screenMargin),
                      children: [
                        // KARTU RINGKASAN OMZET (LUNAS, BON, & TOTAL KESELURUHAN)
                        _buildOmzetBreakdown(currencyFormat),

                        const SizedBox(height: AppSpacing.md),

                        // KARTU REKAP PRODUK TERJUAL PER SALES (CEK FISIK & ARMADA)
                        _buildSalesProductBreakdown(currencyFormat),

                        const SizedBox(height: AppSpacing.lg),

                        // ACTION BAR: Export PDF, CSV, Cetak Semua
                        Row(
                          children: [
                            Expanded(
                              child: OutlinedButton.icon(
                                onPressed: _exportPdf,
                                icon: const Icon(Icons.picture_as_pdf_outlined, size: 18),
                                label: const Text('PDF'),
                                style: OutlinedButton.styleFrom(
                                  padding: const EdgeInsets.symmetric(vertical: 12),
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(AppRadius.button),
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: OutlinedButton.icon(
                                onPressed: _exportCsv,
                                icon: const Icon(Icons.archive_outlined, size: 18),
                                label: const Text('CSV'),
                                style: OutlinedButton.styleFrom(
                                  padding: const EdgeInsets.symmetric(vertical: 12),
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(AppRadius.button),
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: ElevatedButton.icon(
                                onPressed: _printAllStruk,
                                icon: const Icon(Icons.print, size: 18),
                                label: const Text('Cetak'),
                                style: ElevatedButton.styleFrom(
                                  backgroundColor: AppColors.primary,
                                  foregroundColor: Colors.white,
                                  padding: const EdgeInsets.symmetric(vertical: 12),
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(AppRadius.button),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),

                        const SizedBox(height: AppSpacing.lg),

                        // FILTER CHIPS: SEMUA / HANYA LUNAS / HANYA BON / SEMUA PIUTANG BON
                        _buildFilterChips(),

                        const SizedBox(height: AppSpacing.md),

                        // DAFTAR TRANSAKSI
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Text(
                              _statusFilter == 'ALL_BON'
                                  ? 'Semua Piutang Bon (${_displayedTransactions.length})'
                                  : 'Transaksi (${_displayedTransactions.length})',
                              style: const TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w700,
                                color: AppColors.textPrimary,
                              ),
                            ),
                            Text(
                              _statusFilter == 'ALL_BON'
                                  ? 'Monitoring Bon Aktif'
                                  : (_isAllDates
                                      ? 'Semua Tanggal'
                                      : DateFormat('dd MMM yyyy').format(_currentDate)),
                              style: const TextStyle(
                                fontSize: 13,
                                color: AppColors.textSecondary,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: AppSpacing.md),

                        if (_displayedTransactions.isEmpty)
                          EmptyStateWidget(
                            icon: Icons.event_busy_outlined,
                            title: 'Tidak Ada Transaksi',
                            subtitle: _statusFilter == 'ALL_BON'
                                ? 'Tidak ada transaksi piutang bon yang terdeteksi di sistem.'
                                : _filteredTransactions.isEmpty
                                    ? (_isAllDates
                                        ? 'Tidak ada riwayat transaksi yang tercatat di sistem.'
                                        : 'Tidak ada transaksi yang tercatat pada tanggal ${DateFormat('dd MMMM yyyy').format(_currentDate)}.')
                                    : 'Tidak ada transaksi berstatus ${_statusFilter == 'LUNAS' ? 'LUNAS' : (_statusFilter == 'QRIS' ? 'QRIS' : 'BON')} pada tanggal ini.',
                          )
                        else
                          ListView.separated(
                            shrinkWrap: true,
                            physics: const NeverScrollableScrollPhysics(),
                            itemCount: _displayedTransactions.length,
                            separatorBuilder: (_, __) =>
                                const SizedBox(height: AppSpacing.cardGap),
                            itemBuilder: (context, index) {
                              final trx = _displayedTransactions[index];
                              return TransactionCard(
                                transaction: trx,
                                onTap: () {
                                  Navigator.push(
                                    context,
                                    MaterialPageRoute(
                                      builder: (_) => TransactionDetailPage(
                                        transaction: trx,
                                      ),
                                    ),
                                  );
                                },
                              );
                            },
                          ),

                        const SizedBox(height: 40),
                      ],
                    )),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildOmzetBreakdown(NumberFormat currencyFormat) {
    return Column(
      children: [
        // 1. KARTU TOTAL KESELURUHAN OMSET
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(AppSpacing.lg),
          decoration: BoxDecoration(
            gradient: AppColors.omzetGradient,
            borderRadius: BorderRadius.circular(AppRadius.card),
            boxShadow: AppShadow.elevated,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Row(
                    children: [
                      Icon(
                        _isAdmin
                            ? Icons.account_balance_wallet_outlined
                            : Icons.receipt_long_rounded,
                        color: Colors.white70,
                        size: 18,
                      ),
                      const SizedBox(width: 6),
                      Text(
                        _isAdmin ? 'Total Keseluruhan Omzet' : 'Rekap Transaksi Hari Ini',
                        style: TextStyle(
                          color: Colors.white.withOpacity(0.9),
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    decoration: BoxDecoration(
                      color: Colors.white.withOpacity(0.2),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      _isAdmin && _isAllDates
                          ? 'Semua Tanggal • ${_filteredTransactions.length} Nota'
                          : '${DateFormat('dd MMM').format(_currentDate)} • ${_filteredTransactions.length} Nota',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              FittedBox(
                alignment: Alignment.centerLeft,
                fit: BoxFit.scaleDown,
                child: Text(
                  _isAdmin
                      ? currencyFormat.format(_totalKeseluruhan)
                      : '${_filteredTransactions.length} Nota',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 28,
                    fontWeight: FontWeight.w800,
                    letterSpacing: -0.5,
                  ),
                ),
              ),
              const SizedBox(height: 4),
              Text(
                _isAdmin
                    ? 'Lunas: ${_lunasTransactions.length} (${currencyFormat.format(_omzetLunas)}) • Bon Lunas: ${_bonLunasTransactions.length} (${currencyFormat.format(_omzetBonLunas)}) • QRIS: ${_qrisTransactions.length} • Bon: ${_bonTransactions.length}'
                    : 'Lunas: ${_lunasTransactions.length} • Bon Lunas: ${_bonLunasTransactions.length} • QRIS: ${_qrisTransactions.length} • Bon: ${_bonTransactions.length}',
                style: TextStyle(
                  color: Colors.white.withOpacity(0.85),
                  fontSize: 11.5,
                ),
              ),
            ],
          ),
        ),

        const SizedBox(height: 10),

        // 2. KARTU RINCIAN TIPE TRANSAKSI (2x2 GRID SIMETRIS & SERAGAM)
        IntrinsicHeight(
          child: Row(
            children: [
              // KARTU LUNAS (TUNAI)
              Expanded(
                child: _buildBreakdownItemCard(
                  title: 'Lunas',
                  subtitle: 'Tunai Langsung',
                  countText: '${_lunasTransactions.length} Nota',
                  amountText: _isAdmin ? currencyFormat.format(_omzetLunas) : null,
                  icon: Icons.check_circle_outline,
                  color: AppColors.lunas,
                  bgColor: AppColors.lunasBg,
                  isSelected: _statusFilter == 'LUNAS',
                  onTap: () => setState(() => _statusFilter = _statusFilter == 'LUNAS' ? 'SEMUA' : 'LUNAS'),
                ),
              ),
              const SizedBox(width: 8),
              // KARTU BON LUNAS (PELUNASAN)
              Expanded(
                child: _buildBreakdownItemCard(
                  title: 'Bon Lunas',
                  subtitle: 'Pelunasan Piutang',
                  countText: '${_bonLunasTransactions.length} Nota',
                  amountText: _isAdmin ? currencyFormat.format(_omzetBonLunas) : null,
                  icon: Icons.task_alt_rounded,
                  color: const Color(0xFF0CA678),
                  bgColor: const Color(0xFFE6FCF5),
                  isSelected: _statusFilter == 'BON_LUNAS',
                  onTap: () => setState(() => _statusFilter = _statusFilter == 'BON_LUNAS' ? 'SEMUA' : 'BON_LUNAS'),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 8),
        IntrinsicHeight(
          child: Row(
            children: [
              // KARTU QRIS (NON-TUNAI)
              Expanded(
                child: _buildBreakdownItemCard(
                  title: 'QRIS',
                  subtitle: 'Digital / Non-Tunai',
                  countText: '${_qrisTransactions.length} Nota',
                  amountText: _isAdmin ? currencyFormat.format(_omzetQris) : null,
                  icon: Icons.qr_code_2_rounded,
                  color: AppColors.qris,
                  bgColor: AppColors.qrisBg,
                  isSelected: _statusFilter == 'QRIS',
                  onTap: () => setState(() => _statusFilter = _statusFilter == 'QRIS' ? 'SEMUA' : 'QRIS'),
                ),
              ),
              const SizedBox(width: 8),
              // KARTU BON (PIUTANG)
              Expanded(
                child: _buildBreakdownItemCard(
                  title: 'Bon',
                  subtitle: 'Piutang Berjalan',
                  countText: '${_bonTransactions.length} Nota',
                  amountText: _isAdmin ? currencyFormat.format(_omzetBon) : null,
                  icon: Icons.pending_actions_rounded,
                  color: AppColors.bon,
                  bgColor: AppColors.bonBg,
                  isSelected: _statusFilter == 'BON',
                  onTap: () => setState(() => _statusFilter = _statusFilter == 'BON' ? 'SEMUA' : 'BON'),
                ),
              ),
            ],
          ),
        ),

        // 3. KARTU MONITORING BON / TOTAL PIUTANG BON BERJALAN (KHUSUS ADMIN)
        if (_isAdmin && _allActiveBonTransactions.isNotEmpty) ...[
          const SizedBox(height: 10),
          InkWell(
            onTap: () {
              setState(() {
                _statusFilter = _statusFilter == 'ALL_BON' ? 'SEMUA' : 'ALL_BON';
              });
            },
            borderRadius: BorderRadius.circular(AppRadius.card),
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: _statusFilter == 'ALL_BON'
                    ? AppColors.bon.withOpacity(0.18)
                    : const Color(0xFFFFF8E1),
                borderRadius: BorderRadius.circular(AppRadius.card),
                border: Border.all(
                  color: _statusFilter == 'ALL_BON'
                      ? AppColors.bon
                      : Colors.amber.shade600.withOpacity(0.6),
                  width: _statusFilter == 'ALL_BON' ? 2 : 1,
                ),
              ),
              child: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: AppColors.bon.withOpacity(0.15),
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(
                      Icons.account_balance_rounded,
                      size: 20,
                      color: AppColors.bon,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            const Text(
                              'Total Piutang Bon Berjalan',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                                color: AppColors.bon,
                              ),
                            ),
                            const SizedBox(width: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                              decoration: BoxDecoration(
                                color: AppColors.bon,
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
                                '${_allActiveBonTransactions.length} Nota Aktif',
                                style: const TextStyle(
                                  fontSize: 10,
                                  color: Colors.white,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        Text(
                          currencyFormat.format(_totalPiutangBonBerjalan),
                          style: const TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w900,
                            color: AppColors.bon,
                          ),
                        ),
                        const SizedBox(height: 2),
                        const Text(
                          'Sesuai data Monitoring Bon. Ketuk untuk lihat daftar nota bon.',
                          style: TextStyle(
                            fontSize: 10.5,
                            color: AppColors.textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.arrow_forward_ios, size: 14, color: AppColors.bon),
                    tooltip: 'Buka Monitoring Bon (Pelunasan)',
                    onPressed: () {
                      Navigator.push(
                        context,
                        MaterialPageRoute(builder: (_) => const PelunasanPage()),
                      ).then((_) => _fetchTransactions());
                    },
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 8),
          OutlinedButton.icon(
            onPressed: () {
              Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => const CustomerReportPage()),
              ).then((_) => _fetchTransactions());
            },
            icon: const Icon(Icons.people_outline_rounded, size: 18, color: Colors.purple),
            label: const Text(
              'Buka Rekap Bon & Lunas Per Pelanggan',
              style: TextStyle(
                fontWeight: FontWeight.bold,
                color: Colors.purple,
                fontSize: 12.5,
              ),
            ),
            style: OutlinedButton.styleFrom(
              side: const BorderSide(color: Colors.purple),
              padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 14),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(AppRadius.card),
              ),
            ),
          ),
        ],
      ],
    );
  }

  /// Widget Rekapitulasi Produk Terjual per Sales (Fisik Muatan Armada)
  Widget _buildSalesProductBreakdown(NumberFormat currencyFormat) {
    final summaries = _calculateSalesProductSummaries(_filteredTransactions);

    int totalGalon = 0;
    int totalGalonBonus = 0;
    int totalBotol600 = 0;
    int totalBotol600Bonus = 0;
    int totalBotol1500 = 0;
    int totalBotol1500Bonus = 0;
    int totalGelas = 0;
    int totalGelasBonus = 0;
    int totalLainnya = 0;
    int totalLainnyaBonus = 0;
    int totalAllQty = 0;
    int totalAllBonus = 0;

    for (final s in summaries) {
      totalGalon += s.galonQty;
      totalGalonBonus += s.galonBonus;
      totalBotol600 += s.botol600Qty;
      totalBotol600Bonus += s.botol600Bonus;
      totalBotol1500 += s.botol1500Qty;
      totalBotol1500Bonus += s.botol1500Bonus;
      totalGelas += s.gelasQty;
      totalGelasBonus += s.gelasBonus;
      totalLainnya += s.lainnyaQty;
      totalLainnyaBonus += s.lainnyaBonus;
      totalAllQty += s.totalQty;
      totalAllBonus += s.totalBonus;
    }

    String cardTitle;
    if (_isAdmin) {
      if (_selectedSalesUserId != null) {
        final selUser =
            _salesUsers.where((u) => u.id == _selectedSalesUserId).firstOrNull;
        cardTitle = 'Rekap Produk: ${selUser?.name ?? "Sales"}';
      } else {
        cardTitle = 'Rekap Produk Terjual per Sales';
      }
    } else {
      cardTitle = 'Rekap Produk Terjual Hari Ini';
    }

    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(AppRadius.card),
        border: Border.all(color: AppColors.surfaceBorder),
        boxShadow: AppShadow.card,
      ),
      padding: const EdgeInsets.all(AppSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Header Kartu
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Container(
                padding: const EdgeInsets.all(7),
                decoration: BoxDecoration(
                  color: AppColors.primary.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: const Icon(
                  Icons.inventory_2_outlined,
                  size: 18,
                  color: AppColors.primary,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      cardTitle,
                      style: const TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w800,
                        color: AppColors.textPrimary,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 1),
                    const Text(
                      'Pengecekan fisik muatan & armada harian',
                      style: TextStyle(
                        fontSize: 11,
                        color: AppColors.textSecondary,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 8, vertical: 3.5),
                decoration: BoxDecoration(
                  color: AppColors.primary.withValues(alpha: 0.1),
                  borderRadius: BorderRadius.circular(100),
                  border: Border.all(
                      color: AppColors.primary.withValues(alpha: 0.2)),
                ),
                child: Text(
                  '$totalAllQty Unit${totalAllBonus > 0 ? " (+$totalAllBonus)" : ""}',
                  style: const TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    color: AppColors.primary,
                  ),
                ),
              ),
            ],
          ),

          const SizedBox(height: 12),

          if (summaries.isEmpty) ...[
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(vertical: 16),
              alignment: Alignment.center,
              child: const Text(
                'Tidak ada data barang terjual pada periode ini.',
                style: TextStyle(fontSize: 12, color: AppColors.textSecondary),
              ),
            ),
          ] else ...[
            // 1. RINGKASAN AKUMULASI KOMODITAS (SEMUA TOTAL)
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: AppColors.background,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: AppColors.surfaceBorder),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        _selectedSalesUserId != null
                            ? 'TOTAL FISIK KELUAR (SALES INI)'
                            : 'TOTAL FISIK KELUAR SEMUA ARMADA',
                        style: const TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w800,
                          color: AppColors.textSecondary,
                          letterSpacing: 0.3,
                        ),
                      ),
                      Text(
                        '${_filteredTransactions.length} Nota',
                        style: const TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w600,
                          color: AppColors.textSecondary,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  // Row 4 Komoditas Utama
                  Row(
                    children: [
                      Expanded(
                        child: _buildCommodityPill(
                          label: 'Galon',
                          qty: totalGalon,
                          bonus: totalGalonBonus,
                          color: const Color(0xFF0288D1),
                          bgColor: const Color(0xFFE1F5FE),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: _buildCommodityPill(
                          label: 'Botol 600',
                          qty: totalBotol600,
                          bonus: totalBotol600Bonus,
                          color: const Color(0xFF2E7D32),
                          bgColor: const Color(0xFFE8F5E9),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: _buildCommodityPill(
                          label: 'Botol 1,5L',
                          qty: totalBotol1500,
                          bonus: totalBotol1500Bonus,
                          color: const Color(0xFFE65100),
                          bgColor: const Color(0xFFFFF3E0),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: _buildCommodityPill(
                          label: 'Gelas',
                          qty: totalGelas,
                          bonus: totalGelasBonus,
                          color: const Color(0xFF6A1B9A),
                          bgColor: const Color(0xFFF3E5F5),
                        ),
                      ),
                    ],
                  ),
                  if (totalLainnya > 0) ...[
                    const SizedBox(height: 6),
                    Text(
                      '• Produk Lainnya: $totalLainnya unit${totalLainnyaBonus > 0 ? " (+$totalLainnyaBonus bns)" : ""}',
                      style: const TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: AppColors.textSecondary,
                      ),
                    ),
                  ],
                ],
              ),
            ),

            const SizedBox(height: 12),

            // 2. BREAKDOWN PER SALES
            ListView.separated(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              itemCount: summaries.length,
              separatorBuilder: (_, __) => const SizedBox(height: 10),
              itemBuilder: (context, index) {
                final s = summaries[index];
                final isExpanded = _expandedSales.contains(s.salesName);

                return Container(
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: _selectedSalesUserId == s.userId && s.userId != null
                          ? AppColors.primary
                          : AppColors.surfaceBorder,
                      width: _selectedSalesUserId == s.userId && s.userId != null
                          ? 1.5
                          : 1,
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.03),
                        blurRadius: 4,
                        offset: const Offset(0, 1.5),
                      ),
                    ],
                  ),
                  padding: const EdgeInsets.all(11),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // Baris Info Sales
                      Row(
                        children: [
                          CircleAvatar(
                            radius: 15,
                            backgroundColor:
                                AppColors.primary.withValues(alpha: 0.12),
                            child: Text(
                              s.salesName.isNotEmpty
                                  ? s.salesName[0].toUpperCase()
                                  : 'S',
                              style: const TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w800,
                                color: AppColors.primary,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  s.salesName,
                                  style: const TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w800,
                                    color: AppColors.textPrimary,
                                  ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                const SizedBox(height: 1),
                                Text(
                                  _isAdmin
                                      ? '${s.totalNota} Nota • ${currencyFormat.format(s.totalNominal)}'
                                      : '${s.totalNota} Nota Transaksi',
                                  style: const TextStyle(
                                    fontSize: 10.5,
                                    color: AppColors.textSecondary,
                                    fontWeight: FontWeight.w500,
                                  ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ],
                            ),
                          ),
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 7, vertical: 2.5),
                            decoration: BoxDecoration(
                              color: AppColors.primary.withValues(alpha: 0.08),
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Text(
                              '${s.totalQty} Terjual',
                              style: const TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w700,
                                color: AppColors.primary,
                              ),
                            ),
                          ),
                        ],
                      ),

                      const SizedBox(height: 10),

                      // Grid 4 Komoditas Sales Ini (Galon, Botol 600, Botol 1500, Gelas)
                      Row(
                        children: [
                          Expanded(
                            child: _buildSalesItemBadge(
                              title: 'Galon',
                              qty: s.galonQty,
                              bonus: s.galonBonus,
                              color: const Color(0xFF0288D1),
                              bgColor: const Color(0xFFE1F5FE),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: _buildSalesItemBadge(
                              title: 'Btl 600',
                              qty: s.botol600Qty,
                              bonus: s.botol600Bonus,
                              color: const Color(0xFF2E7D32),
                              bgColor: const Color(0xFFE8F5E9),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: _buildSalesItemBadge(
                              title: 'Btl 1.5L',
                              qty: s.botol1500Qty,
                              bonus: s.botol1500Bonus,
                              color: const Color(0xFFE65100),
                              bgColor: const Color(0xFFFFF3E0),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: _buildSalesItemBadge(
                              title: 'Gelas',
                              qty: s.gelasQty,
                              bonus: s.gelasBonus,
                              color: const Color(0xFF6A1B9A),
                              bgColor: const Color(0xFFF3E5F5),
                            ),
                          ),
                        ],
                      ),

                      if (s.lainnyaQty > 0) ...[
                        const SizedBox(height: 6),
                        Text(
                          '• Lainnya: ${s.lainnyaQty} unit${s.lainnyaBonus > 0 ? " (+${s.lainnyaBonus} bns)" : ""}',
                          style: const TextStyle(
                              fontSize: 10.5, color: AppColors.textSecondary),
                        ),
                      ],

                      // Tombol Rincian Item (Expandable) & Filter
                      const SizedBox(height: 8),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          InkWell(
                            onTap: () {
                              setState(() {
                                if (isExpanded) {
                                  _expandedSales.remove(s.salesName);
                                } else {
                                  _expandedSales.add(s.salesName);
                                }
                              });
                            },
                            borderRadius: BorderRadius.circular(6),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 4, vertical: 2),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    isExpanded
                                        ? 'Tutup Rincian'
                                        : 'Rincian Item (${s.itemQuantities.length})',
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w700,
                                      color: Colors.blue.shade700,
                                    ),
                                  ),
                                  Icon(
                                    isExpanded
                                        ? Icons.keyboard_arrow_up
                                        : Icons.keyboard_arrow_down,
                                    size: 16,
                                    color: Colors.blue.shade700,
                                  ),
                                ],
                              ),
                            ),
                          ),
                          if (_isAdmin &&
                              _selectedSalesUserId == null &&
                              s.userId != null)
                            InkWell(
                              onTap: () {
                                setState(() {
                                  _selectedSalesUserId = s.userId;
                                  _applyDateFilter();
                                });
                              },
                              borderRadius: BorderRadius.circular(6),
                              child: const Padding(
                                padding: EdgeInsets.symmetric(
                                    horizontal: 6, vertical: 2),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(Icons.filter_alt_outlined,
                                        size: 12, color: AppColors.primary),
                                    SizedBox(width: 3),
                                    Text(
                                      'Filter Sales Ini',
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w700,
                                        color: AppColors.primary,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                        ],
                      ),

                      // Daftar Rincian Varian Item jika di-expand
                      if (isExpanded) ...[
                        const SizedBox(height: 6),
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(8),
                          decoration: BoxDecoration(
                            color: AppColors.background,
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(color: AppColors.surfaceBorder),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: s.itemQuantities.entries.map((entry) {
                              final bns = s.itemBonuses[entry.key] ?? 0;
                              return Padding(
                                padding:
                                    const EdgeInsets.symmetric(vertical: 2),
                                child: Row(
                                  children: [
                                    Expanded(
                                      child: Text(
                                        '• ${entry.key}',
                                        style: const TextStyle(
                                          fontSize: 11,
                                          color: AppColors.textPrimary,
                                        ),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ),
                                    Text(
                                      '${entry.value} pcs${bns > 0 ? " (+$bns bonus)" : ""}',
                                      style: const TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w700,
                                        color: AppColors.textPrimary,
                                      ),
                                    ),
                                  ],
                                ),
                              );
                            }).toList(),
                          ),
                        ),
                      ],
                    ],
                  ),
                );
              },
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildCommodityPill({
    required String label,
    required int qty,
    required int bonus,
    required Color color,
    required Color bgColor,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: color.withValues(alpha: 0.25)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Text(
            label,
            style: TextStyle(
              fontSize: 9.5,
              fontWeight: FontWeight.w700,
              color: color,
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 2),
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              '$qty',
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w900,
                color: color,
              ),
            ),
          ),
          if (bonus > 0)
            Text(
              '+$bonus bns',
              style: TextStyle(
                fontSize: 8.5,
                fontWeight: FontWeight.w600,
                color: color.withValues(alpha: 0.8),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildSalesItemBadge({
    required String title,
    required int qty,
    required int bonus,
    required Color color,
    required Color bgColor,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 5),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: color.withValues(alpha: 0.2)),
      ),
      child: Column(
        children: [
          Text(
            title,
            style: TextStyle(
              fontSize: 9,
              fontWeight: FontWeight.w700,
              color: color,
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 1),
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              '$qty',
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w900,
                color: color,
              ),
            ),
          ),
          if (bonus > 0)
            Text(
              '+$bonus',
              style: TextStyle(
                fontSize: 8,
                fontWeight: FontWeight.w700,
                color: color,
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildBreakdownItemCard({
    required String title,
    required String subtitle,
    required String countText,
    String? amountText,
    required IconData icon,
    required Color color,
    required Color bgColor,
    required bool isSelected,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(AppRadius.card),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 10),
        decoration: BoxDecoration(
          color: isSelected ? color.withValues(alpha: 0.16) : bgColor,
          borderRadius: BorderRadius.circular(AppRadius.card),
          border: Border.all(
            color: isSelected ? color : color.withValues(alpha: 0.35),
            width: isSelected ? 2 : 1,
          ),
          boxShadow: isSelected
              ? [
                  BoxShadow(
                    color: color.withValues(alpha: 0.15),
                    blurRadius: 4,
                    offset: const Offset(0, 2),
                  ),
                ]
              : null,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(4.5),
                  decoration: BoxDecoration(
                    color: color.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Icon(icon, size: 13, color: color),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    title,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w800,
                      color: color,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const SizedBox(width: 4),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                  decoration: BoxDecoration(
                    color: color.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(100),
                  ),
                  child: Text(
                    countText,
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w700,
                      color: color,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Text(
                amountText ?? countText,
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w900,
                  color: color,
                ),
              ),
            ),
            const SizedBox(height: 1),
            Text(
              subtitle,
              style: const TextStyle(
                fontSize: 10,
                color: AppColors.textSecondary,
                fontWeight: FontWeight.w500,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildFilterChips() {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: [
          FilterChip(
            label: Text('Semua (${_filteredTransactions.length})'),
            selected: _statusFilter == 'SEMUA',
            onSelected: (_) => setState(() => _statusFilter = 'SEMUA'),
            selectedColor: AppColors.primary,
            labelStyle: TextStyle(
              color: _statusFilter == 'SEMUA' ? Colors.white : AppColors.textPrimary,
              fontWeight: FontWeight.w600,
              fontSize: 11.5,
            ),
          ),
          const SizedBox(width: 8),
          FilterChip(
            label: Text('Hanya Lunas (${_lunasTransactions.length})'),
            selected: _statusFilter == 'LUNAS',
            onSelected: (_) => setState(() => _statusFilter = 'LUNAS'),
            selectedColor: AppColors.lunas,
            labelStyle: TextStyle(
              color: _statusFilter == 'LUNAS' ? Colors.white : AppColors.textPrimary,
              fontWeight: FontWeight.w600,
              fontSize: 11.5,
            ),
          ),
          const SizedBox(width: 8),
          FilterChip(
            label: Text('Bon Lunas (${_bonLunasTransactions.length})'),
            selected: _statusFilter == 'BON_LUNAS',
            onSelected: (_) => setState(() => _statusFilter = 'BON_LUNAS'),
            selectedColor: const Color(0xFF0CA678),
            labelStyle: TextStyle(
              color: _statusFilter == 'BON_LUNAS' ? Colors.white : AppColors.textPrimary,
              fontWeight: FontWeight.w600,
              fontSize: 11.5,
            ),
          ),
          const SizedBox(width: 8),
          FilterChip(
            label: Text('QRIS (${_qrisTransactions.length})'),
            selected: _statusFilter == 'QRIS',
            onSelected: (_) => setState(() => _statusFilter = 'QRIS'),
            selectedColor: AppColors.qris,
            labelStyle: TextStyle(
              color: _statusFilter == 'QRIS' ? Colors.white : AppColors.textPrimary,
              fontWeight: FontWeight.w600,
              fontSize: 11.5,
            ),
          ),
          const SizedBox(width: 8),
          FilterChip(
            label: Text(_isAllDates ? 'Nota Bon (${_bonTransactions.length})' : 'Bon Tanggal Ini (${_bonTransactions.length})'),
            selected: _statusFilter == 'BON',
            onSelected: (_) => setState(() => _statusFilter = 'BON'),
            selectedColor: AppColors.bon,
            labelStyle: TextStyle(
              color: _statusFilter == 'BON' ? Colors.white : AppColors.textPrimary,
              fontWeight: FontWeight.w600,
              fontSize: 11.5,
            ),
          ),
          if (_allActiveBonTransactions.isNotEmpty) ...[
            const SizedBox(width: 8),
            FilterChip(
              avatar: const Icon(Icons.pending_actions, size: 14, color: AppColors.bon),
              label: Text('Semua Piutang Bon (${_allActiveBonTransactions.length})'),
              selected: _statusFilter == 'ALL_BON',
              onSelected: (_) => setState(() => _statusFilter = 'ALL_BON'),
              selectedColor: AppColors.bon.withOpacity(0.25),
              side: BorderSide(
                color: _statusFilter == 'ALL_BON' ? AppColors.bon : AppColors.bon.withOpacity(0.4),
                width: _statusFilter == 'ALL_BON' ? 1.5 : 1,
              ),
              labelStyle: const TextStyle(
                color: AppColors.bon,
                fontWeight: FontWeight.w700,
                fontSize: 11.5,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildHorizontalDateStrip() {
    final now = DateTime.now();
    // 14 hari ke belakang sampai hari ini
    final dates = List.generate(15, (index) {
      return now.subtract(Duration(days: 14 - index));
    });

    return Container(
      color: AppColors.surface,
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: SizedBox(
        height: 68,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.screenMargin),
          itemCount: dates.length + 1,
          separatorBuilder: (_, __) => const SizedBox(width: 8),
          itemBuilder: (context, index) {
            if (index == 0) {
              final isSelected = _isAllDates;
              return InkWell(
                onTap: () {
                  setState(() {
                    _isAllDates = true;
                    _statusFilter = 'SEMUA';
                    _applyDateFilter();
                  });
                },
                borderRadius: BorderRadius.circular(14),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 200),
                  width: 64,
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  decoration: BoxDecoration(
                    color: isSelected ? AppColors.primary : AppColors.background,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: isSelected
                          ? AppColors.primary
                          : AppColors.surfaceBorder,
                      width: 1,
                    ),
                  ),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(
                        Icons.calendar_view_month_rounded,
                        size: 16,
                        color: isSelected
                            ? Colors.white.withOpacity(0.9)
                            : AppColors.textSecondary,
                      ),
                      const SizedBox(height: 2),
                      Text(
                        'Semua',
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w800,
                          color: isSelected ? Colors.white : AppColors.textPrimary,
                        ),
                      ),
                      Text(
                        'Tanggal',
                        style: TextStyle(
                          fontSize: 9.5,
                          fontWeight: FontWeight.w500,
                          color: isSelected
                              ? Colors.white.withOpacity(0.85)
                              : AppColors.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
              );
            }

            final date = dates[index - 1];
            final isSelected = !_isAllDates &&
                DateFormat('yyyy-MM-dd').format(date) ==
                    DateFormat('yyyy-MM-dd').format(_currentDate);
            final isToday = DateFormat('yyyy-MM-dd').format(date) ==
                DateFormat('yyyy-MM-dd').format(now);

            return InkWell(
              onTap: () => _onDateSelected(date),
              borderRadius: BorderRadius.circular(14),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 200),
                width: 54,
                padding: const EdgeInsets.symmetric(vertical: 8),
                decoration: BoxDecoration(
                  color: isSelected ? AppColors.primary : AppColors.background,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(
                    color: isSelected
                        ? AppColors.primary
                        : isToday
                            ? AppColors.primary.withValues(alpha: 0.5)
                            : AppColors.surfaceBorder,
                    width: isToday && !isSelected ? 1.5 : 1,
                  ),
                ),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(
                      DateFormat('EEE').format(date),
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: isSelected
                            ? Colors.white.withValues(alpha: 0.85)
                            : AppColors.textSecondary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      DateFormat('d').format(date),
                      style: TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w800,
                        color: isSelected ? Colors.white : AppColors.textPrimary,
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  /// Tab Rekap Per Pelanggan: cari nama konsumen dan lihat seluruh transaksi (termasuk BON)
  /// beserta detail barang & kuantitas yang dibeli per transaksi.
  Widget _buildCustomerRecapTab(NumberFormat currencyFormat) {
    final currencyNoDec =
        NumberFormat.currency(locale: 'id_ID', symbol: 'Rp ', decimalDigits: 0);
    final dateFmt = DateFormat('dd MMM yyyy, HH:mm');

    // Terapkan filter Sales (jika Admin memilih sales) dan opsional filter tanggal
    List<Transaction> sourceList = List<Transaction>.from(_allTransactions);
    if (_isAdmin && _selectedSalesUserId != null) {
      sourceList =
          sourceList.where((t) => t.userId == _selectedSalesUserId).toList();
    }
    if (_isAdmin && !_isAllDates && !_customerAllDates) {
      final dateStr = DateFormat('yyyy-MM-dd').format(_currentDate);
      sourceList = sourceList
          .where((t) => DateFormat('yyyy-MM-dd').format(t.date) == dateStr)
          .toList();
    }

    final query = _customerSearchCtrl.text.trim();
    final recaps = DailyReportCustomerRecapHelper.buildCustomerRecaps(
      sourceList,
      searchQuery: query,
      statusFilter: _customerStatusFilter,
    );

    final totalCustomers = recaps.length;
    final totalTransactions =
        recaps.fold<int>(0, (sum, r) => sum + r.totalNota);
    final totalOmzet = recaps.fold<double>(0.0, (sum, r) => sum + r.totalOmzet);
    final totalBon = recaps.fold<double>(0.0, (sum, r) => sum + r.totalBon);
    final autoExpandSearch = query.isNotEmpty && recaps.length <= 3;

    return ListView(
      padding: const EdgeInsets.all(AppSpacing.screenMargin),
      children: [
        // Search Box Pelanggan
        TextField(
          controller: _customerSearchCtrl,
          onChanged: (_) => setState(() {}),
          decoration: InputDecoration(
            hintText: 'Cari konsumen / toko (cth: Konsumen A)...',
            prefixIcon: const Icon(Icons.search_rounded),
            suffixIcon: _customerSearchCtrl.text.isNotEmpty
                ? IconButton(
                    icon: const Icon(Icons.clear_rounded, size: 20),
                    onPressed: () {
                      _customerSearchCtrl.clear();
                      setState(() {});
                    },
                  )
                : null,
            filled: true,
            fillColor: AppColors.surface,
            contentPadding:
                const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(AppRadius.card),
              borderSide: const BorderSide(color: AppColors.surfaceBorder),
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(AppRadius.card),
              borderSide: const BorderSide(color: AppColors.surfaceBorder),
            ),
          ),
        ),

        const SizedBox(height: 10),

        // Filter Chips Status + Periode
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              _customerChip('Semua (Lunas & BON)', 'SEMUA'),
              const SizedBox(width: 6),
              _customerChip('Punya BON', 'ADA_BON'),
              const SizedBox(width: 6),
              _customerChip('Hanya Nota BON', 'BON_ONLY'),
              const SizedBox(width: 6),
              _customerChip('Hanya Nota Lunas', 'LUNAS_ONLY'),
              if (_isAdmin && !_isAllDates) ...[
                const SizedBox(width: 6),
                FilterChip(
                  label: Text(
                    _customerAllDates
                        ? 'Semua Riwayat'
                        : 'Tgl ${DateFormat('dd MMM').format(_currentDate)}',
                    style: const TextStyle(fontSize: 11.5),
                  ),
                  selected: !_customerAllDates,
                  onSelected: (_) {
                    setState(() => _customerAllDates = !_customerAllDates);
                  },
                ),
              ],
            ],
          ),
        ),

        const SizedBox(height: 10),

        // Ringkasan Agregat Hasil Pencarian Pelanggan
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: AppColors.surface,
            borderRadius: BorderRadius.circular(AppRadius.card),
            border: Border.all(color: AppColors.surfaceBorder),
            boxShadow: AppShadow.card,
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '$totalCustomers Pelanggan • $totalTransactions Transaksi',
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: AppColors.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      'Total Belanja: ${currencyNoDec.format(totalOmzet)}',
                      style: const TextStyle(
                        fontSize: 11.5,
                        color: AppColors.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
              if (totalBon > 0)
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                  decoration: BoxDecoration(
                    color: AppColors.error.withValues(alpha: 0.1),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                      color: AppColors.error.withValues(alpha: 0.3),
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      const Text(
                        'Total BON',
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w700,
                          color: AppColors.error,
                        ),
                      ),
                      Text(
                        currencyNoDec.format(totalBon),
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w800,
                          color: AppColors.error,
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),

        const SizedBox(height: 12),

        if (recaps.isEmpty)
          EmptyStateWidget(
            icon: Icons.person_search_outlined,
            title: 'Pelanggan Tidak Ditemukan',
            subtitle: query.isNotEmpty
                ? 'Tidak ada transaksi yang cocok dengan "$query".'
                : 'Belum ada data transaksi pelanggan untuk ditampilkan.',
          )
        else
          ...recaps.map((recap) {
            final key = recap.customerName.toLowerCase();
            final isExpanded =
                autoExpandSearch || _expandedCustomers.contains(key);

            return Container(
              margin: const EdgeInsets.only(bottom: 10),
              decoration: BoxDecoration(
                color: AppColors.surface,
                borderRadius: BorderRadius.circular(AppRadius.card),
                border: Border.all(
                  color: recap.hasBon
                      ? AppColors.error.withValues(alpha: 0.35)
                      : AppColors.surfaceBorder,
                ),
                boxShadow: AppShadow.card,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Header Kartu Pelanggan
                  InkWell(
                    borderRadius: BorderRadius.circular(AppRadius.card),
                    onTap: () {
                      setState(() {
                        if (_expandedCustomers.contains(key)) {
                          _expandedCustomers.remove(key);
                        } else {
                          _expandedCustomers.add(key);
                        }
                      });
                    },
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              CircleAvatar(
                                radius: 18,
                                backgroundColor: recap.hasBon
                                    ? AppColors.error.withValues(alpha: 0.12)
                                    : AppColors.primary.withValues(alpha: 0.12),
                                child: Text(
                                  recap.customerName.isNotEmpty
                                      ? recap.customerName[0].toUpperCase()
                                      : '?',
                                  style: TextStyle(
                                    fontWeight: FontWeight.w800,
                                    color: recap.hasBon
                                        ? AppColors.error
                                        : AppColors.primary,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      recap.customerName,
                                      style: const TextStyle(
                                        fontSize: 14.5,
                                        fontWeight: FontWeight.w800,
                                        color: AppColors.textPrimary,
                                      ),
                                    ),
                                    if (recap.alamat.isNotEmpty)
                                      Text(
                                        recap.alamat,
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
                              const SizedBox(width: 6),
                              Column(
                                crossAxisAlignment: CrossAxisAlignment.end,
                                children: [
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                      vertical: 3,
                                    ),
                                    decoration: BoxDecoration(
                                      color: recap.hasBon
                                          ? AppColors.error.withValues(alpha: 0.12)
                                          : AppColors.lunas.withValues(alpha: 0.12),
                                      borderRadius: BorderRadius.circular(6),
                                    ),
                                    child: Text(
                                      recap.hasBon
                                          ? 'BON ${recap.notaBon} Nota'
                                          : 'LUNAS',
                                      style: TextStyle(
                                        fontSize: 10.5,
                                        fontWeight: FontWeight.w800,
                                        color: recap.hasBon
                                            ? AppColors.error
                                            : AppColors.lunas,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(height: 4),
                                  Icon(
                                    isExpanded
                                        ? Icons.keyboard_arrow_up_rounded
                                        : Icons.keyboard_arrow_down_rounded,
                                    size: 20,
                                    color: AppColors.textSecondary,
                                  ),
                                ],
                              ),
                            ],
                          ),

                          const SizedBox(height: 10),

                          // Ringkasan Total Nota, Item, Omzet, & BON
                          Row(
                            children: [
                              Expanded(
                                child: _customerStatMini(
                                  'Transaksi',
                                  '${recap.totalNota} Nota',
                                  AppColors.textPrimary,
                                ),
                              ),
                              Expanded(
                                child: _customerStatMini(
                                  'Total Barang',
                                  '${recap.totalQty} Unit${recap.totalBonus > 0 ? " (+${recap.totalBonus})" : ""}',
                                  AppColors.primary,
                                ),
                              ),
                              Expanded(
                                child: _customerStatMini(
                                  'Total Belanja',
                                  currencyNoDec.format(recap.totalOmzet),
                                  AppColors.textPrimary,
                                ),
                              ),
                              if (recap.hasBon)
                                Expanded(
                                  child: _customerStatMini(
                                    'Total BON',
                                    currencyNoDec.format(recap.totalBon),
                                    AppColors.error,
                                  ),
                                ),
                            ],
                          ),

                          if (recap.itemQuantities.isNotEmpty) ...[
                            const SizedBox(height: 8),
                            Wrap(
                              spacing: 6,
                              runSpacing: 4,
                              children: recap.itemQuantities.entries.map((it) {
                                final bns = recap.itemBonuses[it.key] ?? 0;
                                return Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 7,
                                    vertical: 3,
                                  ),
                                  decoration: BoxDecoration(
                                    color: AppColors.background,
                                    borderRadius: BorderRadius.circular(6),
                                    border: Border.all(
                                        color: AppColors.surfaceBorder),
                                  ),
                                  child: Text(
                                    '${it.key}: ${it.value}${bns > 0 ? " (+$bns)" : ""}',
                                    style: const TextStyle(
                                      fontSize: 10.5,
                                      fontWeight: FontWeight.w600,
                                      color: AppColors.textPrimary,
                                    ),
                                  ),
                                );
                              }).toList(),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),

                  // Daftar Lengkap Seluruh Transaksi Pelanggan Ini (termasuk BON + Rincian Item)
                  if (isExpanded) ...[
                    const Divider(height: 1, color: AppColors.surfaceBorder),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Rincian ${recap.transactions.length} Transaksi (${recap.customerName}):',
                            style: const TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w700,
                              color: AppColors.textSecondary,
                            ),
                          ),
                          const SizedBox(height: 8),
                          ...recap.transactions.map((trx) {
                            final isBon = trx.isBon;
                            final isQris = trx.isQris;
                            final statusColor = isBon
                                ? AppColors.error
                                : (isQris ? Colors.blue : AppColors.lunas);
                            final totalUnits = trx.items
                                .fold<int>(0, (s, it) => s + it.quantity);
                            final totalBns = trx.items
                                .fold<int>(0, (s, it) => s + it.bonus);

                            return InkWell(
                              borderRadius: BorderRadius.circular(10),
                              onTap: () {
                                Navigator.push(
                                  context,
                                  MaterialPageRoute(
                                    builder: (_) =>
                                        TransactionDetailPage(transaction: trx),
                                  ),
                                ).then((_) => _fetchTransactions());
                              },
                              child: Container(
                                margin: const EdgeInsets.only(bottom: 8),
                                padding: const EdgeInsets.all(10),
                                decoration: BoxDecoration(
                                  color: AppColors.background,
                                  borderRadius: BorderRadius.circular(10),
                                  border: Border.all(
                                    color: isBon
                                        ? AppColors.error.withValues(alpha: 0.35)
                                        : AppColors.surfaceBorder,
                                  ),
                                ),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Row(
                                      children: [
                                        Expanded(
                                          child: Text(
                                            trx.id_transaksi,
                                            style: const TextStyle(
                                              fontSize: 12.5,
                                              fontWeight: FontWeight.w800,
                                              color: AppColors.textPrimary,
                                            ),
                                          ),
                                        ),
                                        if (trx.isOffline)
                                          Container(
                                            margin:
                                                const EdgeInsets.only(right: 5),
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 6,
                                              vertical: 2,
                                            ),
                                            decoration: BoxDecoration(
                                              color: Colors.amber.shade100,
                                              borderRadius:
                                                  BorderRadius.circular(4),
                                            ),
                                            child: Text(
                                              'Offline',
                                              style: TextStyle(
                                                fontSize: 9.5,
                                                fontWeight: FontWeight.w700,
                                                color: Colors.amber.shade900,
                                              ),
                                            ),
                                          ),
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 7,
                                            vertical: 2,
                                          ),
                                          decoration: BoxDecoration(
                                            color: statusColor.withValues(
                                                alpha: 0.12),
                                            borderRadius:
                                                BorderRadius.circular(4),
                                          ),
                                          child: Text(
                                            trx.status.toUpperCase(),
                                            style: TextStyle(
                                              fontSize: 10,
                                              fontWeight: FontWeight.w800,
                                              color: statusColor,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                    const SizedBox(height: 3),
                                    Text(
                                      '${dateFmt.format(trx.date)}${trx.userName != null && trx.userName!.isNotEmpty ? " • Sales: ${trx.userName}" : ""}',
                                      style: const TextStyle(
                                        fontSize: 11,
                                        color: AppColors.textSecondary,
                                      ),
                                    ),
                                    const SizedBox(height: 6),
                                    if (trx.items.isEmpty)
                                      const Text(
                                        'Rincian produk tidak tersedia',
                                        style: TextStyle(
                                          fontSize: 11,
                                          fontStyle: FontStyle.italic,
                                          color: AppColors.textSecondary,
                                        ),
                                      )
                                    else
                                      ...trx.items.map((item) {
                                        return Padding(
                                          padding:
                                              const EdgeInsets.only(bottom: 3),
                                          child: Row(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: [
                                              const Text(
                                                '• ',
                                                style: TextStyle(
                                                  fontSize: 11.5,
                                                  color: AppColors.primary,
                                                  fontWeight: FontWeight.w700,
                                                ),
                                              ),
                                              Expanded(
                                                child: Text(
                                                  '${item.name} (${item.quantity}x${item.bonus > 0 ? " +${item.bonus} bns" : ""})',
                                                  style: const TextStyle(
                                                    fontSize: 11.5,
                                                    color: AppColors.textPrimary,
                                                  ),
                                                ),
                                              ),
                                              Text(
                                                currencyNoDec
                                                    .format(item.subtotal),
                                                style: const TextStyle(
                                                  fontSize: 11.5,
                                                  fontWeight: FontWeight.w600,
                                                  color: AppColors.textPrimary,
                                                ),
                                              ),
                                            ],
                                          ),
                                        );
                                      }),
                                    const Divider(
                                        height: 10,
                                        color: AppColors.surfaceBorder),
                                    Row(
                                      mainAxisAlignment:
                                          MainAxisAlignment.spaceBetween,
                                      children: [
                                        Text(
                                          'Total $totalUnits unit${totalBns > 0 ? " (+$totalBns bns)" : ""}',
                                          style: const TextStyle(
                                            fontSize: 11,
                                            fontWeight: FontWeight.w600,
                                            color: AppColors.textSecondary,
                                          ),
                                        ),
                                        Text(
                                          currencyFormat.format(trx.total),
                                          style: TextStyle(
                                            fontSize: 12.5,
                                            fontWeight: FontWeight.w800,
                                            color: isBon
                                                ? AppColors.error
                                                : AppColors.textPrimary,
                                          ),
                                        ),
                                      ],
                                    ),
                                    if (trx.isBonLunas &&
                                        trx.tanggalPelunasan != null) ...[
                                      const SizedBox(height: 2),
                                      Text(
                                        'Dilunasi: ${DateFormat('dd MMM yyyy').format(trx.tanggalPelunasan!)}',
                                        style: const TextStyle(
                                          fontSize: 10.5,
                                          color: AppColors.lunas,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                            );
                          }),
                        ],
                      ),
                    ),
                  ],
                ],
              ),
            );
          }),

        const SizedBox(height: 40),
      ],
    );
  }

  Widget _customerChip(String label, String value) {
    final isSelected = _customerStatusFilter == value;
    return ChoiceChip(
      label: Text(
        label,
        style: TextStyle(
          fontSize: 11.5,
          fontWeight: isSelected ? FontWeight.w700 : FontWeight.w500,
        ),
      ),
      selected: isSelected,
      onSelected: (_) => setState(() => _customerStatusFilter = value),
    );
  }

  Widget _customerStatMini(String label, String value, Color valueColor) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: const TextStyle(
            fontSize: 10,
            color: AppColors.textSecondary,
          ),
        ),
        const SizedBox(height: 1),
        Text(
          value,
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w800,
            color: valueColor,
          ),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      ],
    );
  }
}
