import 'package:flutter_test/flutter_test.dart';
import 'package:kasir_kutacane/models/transaction.dart';
import 'package:kasir_kutacane/models/transactionItem.dart';
import 'package:kasir_kutacane/models/user_model.dart';
import 'package:kasir_kutacane/services/auth_service.dart';
import 'package:kasir_kutacane/services/offline_sync_service.dart';
import 'package:kasir_kutacane/services/supabase_sync_service.dart';

Transaction _makeTrx({
  required String idTransaksi,
  required String customerName,
  required DateTime date,
  required double total,
  int? userId,
  String? userName,
  String itemName = 'Galon Isi Saja',
  String tyunit = 'BV03',
  int qty = 5,
}) {
  return Transaction(
    id: idTransaksi,
    id_transaksi: idTransaksi,
    customerName: customerName,
    date: date,
    alamat: 'Kutacane',
    items: [
      TransactionItem.fromData(
        name: itemName,
        price: 16000,
        quantity: qty,
        bonus: 0,
        tyunit: tyunit,
      ),
    ],
    total: total,
    status: 'LUNAS',
    userId: userId,
    userName: userName,
  );
}

void main() {
  final adminUser = UserModel(
    id: 1,
    name: 'admin',
    username: 'admin',
    email: 'admin@gmail.com',
    role: 'admin',
    isAdmin: true,
    canManageStock: true,
  );
  final sales1 = UserModel(
    id: 2,
    name: 'Sales 1',
    username: 'sales1',
    email: 'sales1@gmail.com',
    role: 'user',
    isAdmin: false,
    canManageStock: false,
  );
  final sales2 = UserModel(
    id: 3,
    name: 'Sales 2',
    username: 'sales2',
    email: 'sales2@gmail.com',
    role: 'user',
    isAdmin: false,
    canManageStock: false,
  );
  final sales10 = UserModel(
    id: 10,
    name: 'Sales 10',
    username: 'sales10',
    email: 'sales10@gmail.com',
    role: 'user',
    isAdmin: false,
    canManageStock: false,
  );
  final allUsers = [adminUser, sales1, sales2, sales10];

  group('Kepemilikan Transaksi & Isolasi Supabase/Lokal Per Sales', () {
    test('Transaction.fromJson membaca sales_name dari skema Supabase', () {
      final trx = Transaction.fromJson({
        'id_transaksi': 'Trx-20261202-0010',
        'customer_name': 'Toko Harmoni',
        'alamat': 'Kutacane',
        'tanggal': '2026-12-02T10:15:00',
        'total': 80000,
        'status': 'LUNAS',
        'sales_name': 'Sales 2',
      });

      expect(trx.userName, 'Sales 2');
      expect(AuthService.doesTransactionBelongToUser(trx, sales2), isTrue);
      expect(AuthService.doesTransactionBelongToUser(trx, sales1), isFalse);
    });

    test('isSupabaseRowOwnedByUser memisahkan Sales 1, Sales 2, Sales 10, dan orphan row', () {
      final sbRowSales1 = {'id_transaksi': 'Trx-1', 'sales_name': 'Sales 1'};
      final sbRowSales2 = {'id_transaksi': 'Trx-2', 'sales_name': 'sales2'};
      final sbRowSales10 = {'id_transaksi': 'Trx-3', 'sales_name': 'Sales 10'};
      final sbRowOrphan = {'id_transaksi': 'Trx-4', 'sales_name': null};

      expect(SupabaseSyncService.isSupabaseRowOwnedByUser(sbRowSales1, allUsers, sales1), isTrue);
      expect(SupabaseSyncService.isSupabaseRowOwnedByUser(sbRowSales1, allUsers, sales2), isFalse);
      expect(SupabaseSyncService.isSupabaseRowOwnedByUser(sbRowSales10, allUsers, sales1), isFalse);
      expect(SupabaseSyncService.isSupabaseRowOwnedByUser(sbRowSales2, allUsers, sales2), isTrue);
      expect(SupabaseSyncService.isSupabaseRowOwnedByUser(sbRowSales2, allUsers, adminUser), isFalse);
      expect(SupabaseSyncService.isSupabaseRowOwnedByUser(sbRowOrphan, allUsers, sales1), isFalse);
      expect(SupabaseSyncService.isSupabaseRowOwnedByUser(sbRowOrphan, allUsers, sales2), isFalse);
    });

    test('filterTransactionsForUser & filterTransactionsForSync memisahkan antrean Sales 1 dan Sales 2', () {
      final trxS1 = _makeTrx(
        idTransaksi: 'Trx-20261202-0007',
        customerName: 'Kios Mawar',
        date: DateTime(2026, 12, 2, 10, 0),
        total: 80000,
        userId: 2,
        userName: 'Sales 1',
      );
      final trxS2 = _makeTrx(
        idTransaksi: 'Trx-20261202-0008',
        customerName: 'Warung Melati',
        date: DateTime(2026, 12, 2, 10, 5),
        total: 96000,
        userId: 3,
        userName: 'Sales 2',
      );
      final trxAdmin = _makeTrx(
        idTransaksi: 'Trx-20261202-0009',
        customerName: 'Toko Pusat',
        date: DateTime(2026, 12, 2, 10, 10),
        total: 160000,
        userId: 1,
        userName: 'admin',
      );
      final combined = [trxS1, trxS2, trxAdmin];

      // Tampilan untuk masing-masing sales hanya melihat miliknya sendiri
      final viewS1 = OfflineSyncService.filterTransactionsForUser(combined, sales1);
      final viewS2 = OfflineSyncService.filterTransactionsForUser(combined, sales2);
      final viewAdmin = OfflineSyncService.filterTransactionsForUser(combined, adminUser);

      expect(viewS1.map((e) => e.id_transaksi).toList(), ['Trx-20261202-0007']);
      expect(viewS2.map((e) => e.id_transaksi).toList(), ['Trx-20261202-0008']);
      expect(viewAdmin.length, 3);

      // Sinkronisasi ke server: setiap akun HANYA mengirim nota miliknya agar token sesuai
      final syncS1 = OfflineSyncService.filterTransactionsForSync(combined, sales1);
      final syncS2 = OfflineSyncService.filterTransactionsForSync(combined, sales2);
      final syncAdmin = OfflineSyncService.filterTransactionsForSync(combined, adminUser);

      expect(syncS1.map((e) => e.id_transaksi).toList(), ['Trx-20261202-0007']);
      expect(syncS2.map((e) => e.id_transaksi).toList(), ['Trx-20261202-0008']);
      expect(syncAdmin.map((e) => e.id_transaksi).toList(), ['Trx-20261202-0009']);
    });

    test('isSameTransaction mencegah hapus/duplikasi keliru saat tabrakan ID atau pelanggan sama antar sales', () {
      // Kasus 1: ID sama persis (tabrakan nomor offline), tetapi pemilik dan pelanggan berbeda
      final s1Offline = _makeTrx(
        idTransaksi: 'Trx-20261202-0007',
        customerName: 'Toko A',
        date: DateTime(2026, 12, 2, 11, 0, 0),
        total: 80000,
        userId: 2,
        userName: 'Sales 1',
      );
      final s2Offline = _makeTrx(
        idTransaksi: 'Trx-20261202-0007',
        customerName: 'Toko B',
        date: DateTime(2026, 12, 2, 11, 0, 2),
        total: 80000,
        userId: 3,
        userName: 'Sales 2',
      );
      expect(OfflineSyncService.isSameTransaction(s1Offline, s2Offline), isFalse);

      // Kasus 2: Nama pelanggan identik ("Konsumen D Rumah") dalam <= 5 detik & total sama, tapi sales berbeda
      final s1WalkIn = _makeTrx(
        idTransaksi: 'Trx-20261202-0010',
        customerName: 'Konsumen D Rumah',
        date: DateTime(2026, 12, 2, 11, 5, 0),
        total: 80000,
        userId: 2,
        userName: 'Sales 1',
      );
      final s2WalkIn = _makeTrx(
        idTransaksi: 'Trx-20261202-0011',
        customerName: 'Konsumen D Rumah',
        date: DateTime(2026, 12, 2, 11, 5, 3),
        total: 80000,
        userId: 3,
        userName: 'Sales 2',
      );
      expect(OfflineSyncService.isSameTransaction(s1WalkIn, s2WalkIn), isFalse);

      // Kasus 3: Sales yang sama, ID berbeda akibat failover Supabase -> HARUS terdeteksi sebagai duplikat
      final s1RetryDiffId = _makeTrx(
        idTransaksi: 'Trx-20261202-0015',
        customerName: 'Konsumen D Rumah',
        date: DateTime(2026, 12, 2, 11, 5, 2),
        total: 80000,
        userId: 2,
        userName: 'Sales 1',
      );
      expect(OfflineSyncService.isSameTransaction(s1WalkIn, s1RetryDiffId), isTrue);
    });

    test('generateNextTransactionId membuat nomor urut bebas tabrakan format 17 karakter', () {
      final nextId = OfflineSyncService.generateNextTransactionId(
        DateTime(2026, 12, 2),
        ['Trx-20261202-0006', 'Trx-20261202-0007', 'Trx-20261201-0099'],
      );
      expect(nextId, 'Trx-20261202-0008');
      expect(nextId.length, 17);
    });
  });
}
