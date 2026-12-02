import 'package:flutter_test/flutter_test.dart';
import 'package:kasir_kutacane/models/transaction.dart';
import 'package:kasir_kutacane/models/transactionItem.dart';
import 'package:kasir_kutacane/pages/dailyreport.dart';
import 'package:kasir_kutacane/pages/stock_flow_report_page.dart';

void main() {
  group('Daily Report - Rekap Produk Terjual Per Sales Tests', () {
    test('Kalkulasi produk terjual per sales memetakan Galon, Botol 600, Botol 1500, dan Gelas dengan tepat', () {
      final List<Transaction> dummyTransactions = [
        // Transaksi Sales 1: 30 Galon isi saja + 5 Galon Baru (+2 bonus)
        Transaction(
          id: 'TRX-S1-01',
          id_transaksi: 'TRX-S1-01',
          customerName: 'Toko Berkah',
          date: DateTime(2026, 11, 20, 9, 30),
          alamat: 'Kutacane',
          userId: 1,
          userName: 'Sales 1',
          items: [
            TransactionItem.fromData(
              name: 'Boneva Galon isi saja',
              price: 13000,
              quantity: 30,
              bonus: 0,
              tyunit: 'BV02',
            ),
            TransactionItem.fromData(
              name: 'Boneva Galon + isi',
              price: 75000,
              quantity: 5,
              bonus: 2,
              tyunit: 'BV06',
            ),
          ],
          total: (30 * 13000) + (5 * 75000),
          status: 'LUNAS',
        ),

        // Transaksi Sales 1 Nota 2: 10 Botol 600ml
        Transaction(
          id: 'TRX-S1-02',
          id_transaksi: 'TRX-S1-02',
          customerName: 'Kios Mawar',
          date: DateTime(2026, 11, 20, 11, 0),
          alamat: 'Babussalam',
          userId: 1,
          userName: 'Sales 1',
          items: [
            TransactionItem.fromData(
              name: 'Boneva Botol 600 Ml',
              price: 37000,
              quantity: 10,
              bonus: 1,
              tyunit: 'BV09',
            ),
          ],
          total: 10 * 37000,
          status: 'LUNAS',
        ),

        // Transaksi Sales 2: 15 Botol 1.5L + 40 Gelas
        Transaction(
          id: 'TRX-S2-01',
          id_transaksi: 'TRX-S2-01',
          customerName: 'Warung Bu Siti',
          date: DateTime(2026, 11, 20, 10, 15),
          alamat: 'Lawe Sigala',
          userId: 2,
          userName: 'Sales 2',
          items: [
            TransactionItem.fromData(
              name: 'Boneva Botol 1,5 L',
              price: 41000,
              quantity: 15,
              bonus: 0,
              tyunit: 'BV15',
            ),
            TransactionItem.fromData(
              name: 'Boneva Gelas',
              price: 22000,
              quantity: 40,
              bonus: 3,
              tyunit: 'BV20',
            ),
          ],
          total: (15 * 41000) + (40 * 22000),
          status: 'BON',
        ),
      ];

      // Simulasi kalkulasi seperti yang dilakukan _calculateSalesProductSummaries
      final Map<String, SalesProductSummary> map = {};

      for (final trx in dummyTransactions) {
        final key = trx.userId != null ? 'user_${trx.userId}' : (trx.userName ?? 'Admin');
        final summary = map.putIfAbsent(
          key,
          () => SalesProductSummary(
            userId: trx.userId,
            salesName: trx.userName ?? 'Sales',
          ),
        );

        summary.totalNota += 1;
        summary.totalNominal += trx.total;

        for (final item in trx.items) {
          final kelompok = StockFlowReportPage.resolveCommodityKelompok(
            tyunit: item.tyunit,
            itemName: item.name,
          );

          switch (kelompok) {
            case 'GALON':
              summary.galonQty += item.quantity;
              summary.galonBonus += item.bonus;
              break;
            case 'BOTOL_600':
              summary.botol600Qty += item.quantity;
              summary.botol600Bonus += item.bonus;
              break;
            case 'BOTOL_1500':
              summary.botol1500Qty += item.quantity;
              summary.botol1500Bonus += item.bonus;
              break;
            case 'GELAS':
              summary.gelasQty += item.quantity;
              summary.gelasBonus += item.bonus;
              break;
            default:
              summary.lainnyaQty += item.quantity;
              summary.lainnyaBonus += item.bonus;
              break;
          }

          final itemName = item.name.trim();
          summary.itemQuantities[itemName] = (summary.itemQuantities[itemName] ?? 0) + item.quantity;
          if (item.bonus > 0) {
            summary.itemBonuses[itemName] = (summary.itemBonuses[itemName] ?? 0) + item.bonus;
          }
        }
      }

      final list = map.values.toList();
      list.sort((a, b) => b.totalQty.compareTo(a.totalQty));

      // Verifikasi Sales 1
      final s1 = list.firstWhere((s) => s.salesName == 'Sales 1');
      expect(s1.totalNota, 2);
      expect(s1.galonQty, 35); // 30 isi saja + 5 +isi
      expect(s1.galonBonus, 2);
      expect(s1.botol600Qty, 10);
      expect(s1.botol600Bonus, 1);
      expect(s1.botol1500Qty, 0);
      expect(s1.gelasQty, 0);
      expect(s1.totalQty, 45); // 35 galon + 10 botol 600
      expect(s1.totalBonus, 3); // 2 bonus galon + 1 bonus botol 600
      expect(s1.itemQuantities['Boneva Galon isi saja'], 30);
      expect(s1.itemQuantities['Boneva Galon + isi'], 5);
      expect(s1.itemBonuses['Boneva Galon + isi'], 2);

      // Verifikasi Sales 2
      final s2 = list.firstWhere((s) => s.salesName == 'Sales 2');
      expect(s2.totalNota, 1);
      expect(s2.galonQty, 0);
      expect(s2.botol600Qty, 0);
      expect(s2.botol1500Qty, 15);
      expect(s2.botol1500Bonus, 0);
      expect(s2.gelasQty, 40);
      expect(s2.gelasBonus, 3);
      expect(s2.totalQty, 55); // 15 botol 1.5L + 40 gelas
      expect(s2.totalBonus, 3);
      expect(s2.itemQuantities['Boneva Gelas'], 40);
      expect(s2.itemBonuses['Boneva Gelas'], 3);

      // Akumulasi Fisik Keseluruhan Armada
      final totalGalon = list.fold<int>(0, (sum, s) => sum + s.galonQty);
      final totalBotol600 = list.fold<int>(0, (sum, s) => sum + s.botol600Qty);
      final totalBotol1500 = list.fold<int>(0, (sum, s) => sum + s.botol1500Qty);
      final totalGelas = list.fold<int>(0, (sum, s) => sum + s.gelasQty);

      expect(totalGalon, 35);
      expect(totalBotol600, 10);
      expect(totalBotol1500, 15);
      expect(totalGelas, 40);
    });
  });
}
