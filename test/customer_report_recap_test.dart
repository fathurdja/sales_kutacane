import 'package:flutter_test/flutter_test.dart';
import 'package:kasir_kutacane/models/transaction.dart';
import 'package:kasir_kutacane/models/transactionItem.dart';
import 'package:kasir_kutacane/models/user_model.dart';
import 'package:kasir_kutacane/pages/dailyreport.dart';
import 'package:kasir_kutacane/services/offline_sync_service.dart';

void main() {
  final sales1 = UserModel(
    id: 2,
    name: 'Sales 1',
    username: 'sales1',
    email: 'sales1@gmail.com',
    role: 'user',
    isAdmin: false,
    canManageStock: false,
  );

  final transactions = [
    Transaction(
      id: 'Trx-20261202-0001',
      id_transaksi: 'Trx-20261202-0001',
      customerName: 'Konsumen A',
      date: DateTime(2026, 12, 2, 10, 0),
      alamat: 'Kutacane Kota',
      userId: 2,
      userName: 'Sales 1',
      status: 'BON',
      total: 160000 + 74000,
      items: [
        TransactionItem.fromData(
          name: 'Boneva Galon isi saja',
          price: 16000,
          quantity: 10,
          bonus: 1,
          tyunit: 'BV03',
        ),
        TransactionItem.fromData(
          name: 'Boneva Botol 600 Ml',
          price: 37000,
          quantity: 2,
          bonus: 0,
          tyunit: 'BV09',
        ),
      ],
    ),
    Transaction(
      id: 'Trx-20261201-0005',
      id_transaksi: 'Trx-20261201-0005',
      customerName: 'konsumen a',
      date: DateTime(2026, 12, 1, 14, 30),
      alamat: 'Kutacane Kota',
      userId: 2,
      userName: 'Sales 1',
      status: 'LUNAS',
      total: 375000,
      items: [
        TransactionItem.fromData(
          name: 'Boneva Galon + isi',
          price: 75000,
          quantity: 5,
          bonus: 0,
          tyunit: 'BV06',
        ),
      ],
    ),
    Transaction(
      id: 'Trx-20261130-0010',
      id_transaksi: 'Trx-20261130-0010',
      customerName: 'Konsumen A',
      date: DateTime(2026, 11, 30, 9, 15),
      alamat: 'Kutacane Kota',
      userId: 2,
      userName: 'Sales 1',
      status: 'SUDAH DIBAYAR SEBAGIAN',
      total: 88000,
      items: [
        TransactionItem.fromData(
          name: 'Boneva Gelas',
          price: 22000,
          quantity: 4,
          bonus: 1,
          tyunit: 'BV20',
        ),
      ],
    ),
    Transaction(
      id: 'Trx-20261202-0002',
      id_transaksi: 'Trx-20261202-0002',
      customerName: 'Toko B',
      date: DateTime(2026, 12, 2, 11, 0),
      alamat: 'Lawe Sigala',
      userId: 3,
      userName: 'Sales 2',
      status: 'LUNAS',
      total: 130000,
      items: [
        TransactionItem.fromData(
          name: 'Boneva Galon isi saja',
          price: 13000,
          quantity: 10,
          bonus: 0,
          tyunit: 'BV02',
        ),
      ],
    ),
  ];

  group('DailyReportCustomerRecapHelper - Rekap Per Pelanggan', () {
    test(
      'mencari Konsumen A menampilkan seluruh transaksi (LUNAS, BON, SUDAH DIBAYAR SEBAGIAN) beserta rincian barang & qty per transaksi',
      () {
        final recaps = DailyReportCustomerRecapHelper.buildCustomerRecaps(
          transactions,
          searchQuery: 'Konsumen A',
          statusFilter: 'SEMUA',
        );

        expect(recaps.length, 1);
        final recap = recaps.first;
        expect(recap.customerName, 'Konsumen A');
        expect(recap.totalNota, 3);
        expect(recap.notaBon, 2); // BON + SUDAH DIBAYAR SEBAGIAN
        expect(recap.notaLunas, 1);
        expect(recap.hasBon, isTrue);
        expect(recap.totalQty, 10 + 2 + 5 + 4);
        expect(recap.totalBonus, 2);
        expect(recap.totalBon, 234000 + 88000);
        expect(recap.totalLunas, 375000);
        expect(recap.totalOmzet, 234000 + 375000 + 88000);

        // Akumulasi item dibeli
        expect(recap.itemQuantities['Boneva Galon isi saja'], 10);
        expect(recap.itemBonuses['Boneva Galon isi saja'], 1);
        expect(recap.itemQuantities['Boneva Botol 600 Ml'], 2);
        expect(recap.itemQuantities['Boneva Galon + isi'], 5);
        expect(recap.itemQuantities['Boneva Gelas'], 4);
        expect(recap.itemBonuses['Boneva Gelas'], 1);

        // Urutan transaksi terbaru ke terlama + detail items per transaksi lengkap
        expect(recap.transactions.map((t) => t.id_transaksi).toList(), [
          'Trx-20261202-0001',
          'Trx-20261201-0005',
          'Trx-20261130-0010',
        ]);
        expect(recap.transactions.first.items.length, 2);
        expect(recap.transactions.first.items[0].name, 'Boneva Galon isi saja');
        expect(recap.transactions.first.items[0].quantity, 10);
        expect(recap.transactions.first.items[0].bonus, 1);
      },
    );

    test('filter ADA_BON vs BON_ONLY vs LUNAS_ONLY bekerja akurat', () {
      final adaBon = DailyReportCustomerRecapHelper.buildCustomerRecaps(
        transactions,
        statusFilter: 'ADA_BON',
      );
      expect(adaBon.length, 1);
      expect(adaBon.first.customerName, 'Konsumen A');
      expect(adaBon.first.totalNota, 3); // Semua transaksi Konsumen A ikut tampil

      final bonOnly = DailyReportCustomerRecapHelper.buildCustomerRecaps(
        transactions,
        statusFilter: 'BON_ONLY',
      );
      expect(bonOnly.length, 1);
      expect(bonOnly.first.totalNota, 2);
      expect(bonOnly.first.transactions.every((t) => t.isBon), isTrue);

      final lunasOnly = DailyReportCustomerRecapHelper.buildCustomerRecaps(
        transactions,
        statusFilter: 'LUNAS_ONLY',
      );
      expect(lunasOnly.length, 2); // Toko B & 1 nota Lunas Konsumen A
      expect(
        lunasOnly.every((r) => r.transactions.every((t) => !t.isBon)),
        isTrue,
      );
    });

    test('isolasi per sales tetap terjaga saat rekap pelanggan digunakan oleh Sales 1', () {
      final sales1Only = OfflineSyncService.filterTransactionsForUser(
        transactions,
        sales1,
      );
      final recaps = DailyReportCustomerRecapHelper.buildCustomerRecaps(
        sales1Only,
      );

      expect(recaps.map((r) => r.customerName).toList(), ['Konsumen A']);
    });
  });
}
