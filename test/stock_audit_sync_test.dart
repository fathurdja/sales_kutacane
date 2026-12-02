import 'package:flutter_test/flutter_test.dart';
import 'package:kasir_kutacane/models/stock_group.dart';
import 'package:kasir_kutacane/models/transaction.dart';
import 'package:kasir_kutacane/models/transactionItem.dart';
import 'package:kasir_kutacane/models/user_model.dart';
import 'package:kasir_kutacane/services/offline_sync_service.dart';
import 'package:kasir_kutacane/services/pending_stock_sync_service.dart';
import 'package:kasir_kutacane/services/stock_api_service.dart';
import 'package:kasir_kutacane/services/supabase_sync_service.dart';

Transaction _makeTrx({
  required String idTransaksi,
  required String customerName,
  required DateTime date,
  required List<TransactionItem> items,
  required double total,
  String status = 'Lunas',
}) {
  return Transaction(
    id: idTransaksi,
    id_transaksi: idTransaksi,
    customerName: customerName,
    date: date,
    alamat: 'Kutacane',
    items: items,
    total: total,
    status: status,
  );
}

void main() {
  group('StockApiService.reconcileWithAuditData', () {
    test(
      'mengoreksi selisih +54 terjual GALON (BV03 & BV04) sesuai audit menjadi sisa 87',
      () {
        final serverGroups = [
          StockGroup(
            kelompok: 'GALON',
            displayName: 'Galon',
            unitName: 'Galon',
            stockAwal: 2453,
            totalTerjual: 2420,
            sisaStock: 33,
            jumlahProduk: 7,
            rincianProduk: [
              StockVariantDetail(
                tyunit: 'BV01',
                namaProduk: 'Galon + Isi',
                harga: 40000,
                terjual: 15,
              ),
              StockVariantDetail(
                tyunit: 'BV02',
                namaProduk: 'Galon Isi Saja (Normal)',
                harga: 15000,
                terjual: 789,
              ),
              StockVariantDetail(
                tyunit: 'BV03',
                namaProduk: 'Galon Isi Saja (Grosir)',
                harga: 6000,
                terjual: 1237, // bug backend +26 setelah delete
              ),
              StockVariantDetail(
                tyunit: 'BV04',
                namaProduk: 'Galon Isi Saja (Agen)',
                harga: 5000,
                terjual: 327, // bug backend +28
              ),
              StockVariantDetail(
                tyunit: 'BV06',
                namaProduk: 'Galon Pinjam',
                harga: 7000,
                terjual: 43,
              ),
              StockVariantDetail(
                tyunit: 'BV07',
                namaProduk: 'Galon Bonus',
                harga: 0,
                terjual: 9,
              ),
            ],
          ),
        ];

        final monitoringDaily = [
          {
            'tanggal': '2026-11-10',
            'rincian': [
              {'kdklp': 'GALON', 'stok_tambahan': 2000},
            ],
          },
          {
            'tanggal': '2026-12-01',
            'rincian': [
              {'kdklp': 'GALON', 'stok_tambahan': 453},
            ],
          },
        ];

        final serverTransactions = [
          // Sebelum baseline audit (2026-11-09) harus diabaikan
          _makeTrx(
            idTransaksi: 'Trx-20261109-0001',
            customerName: 'Uji Lama',
            date: DateTime(2026, 11, 9, 10, 0),
            items: [
              TransactionItem.fromData(
                name: 'Galon Isi Saja',
                price: 6000,
                quantity: 99,
                bonus: 0,
                tyunit: 'BV03',
              ),
            ],
            total: 594000,
          ),
          // Transaksi nyata sejak 2026-11-10: total 2366 GALON
          _makeTrx(
            idTransaksi: 'Trx-20261201-0010',
            customerName: 'Toko A',
            date: DateTime(2026, 12, 1, 9, 0),
            items: [
              TransactionItem.fromData(
                name: 'Galon + Isi',
                price: 40000,
                quantity: 15,
                bonus: 0,
                tyunit: 'BV01',
              ),
              TransactionItem.fromData(
                name: 'Galon Isi Saja (Normal)',
                price: 15000,
                quantity: 789,
                bonus: 0,
                tyunit: 'BV02',
              ),
              TransactionItem.fromData(
                name: 'Galon Isi Saja (Grosir)',
                price: 6000,
                quantity: 1211,
                bonus: 0,
                tyunit: 'BV03',
              ),
              TransactionItem.fromData(
                name: 'Galon Isi Saja (Agen)',
                price: 5000,
                quantity: 299,
                bonus: 0,
                tyunit: 'BV04',
              ),
              TransactionItem.fromData(
                name: 'Galon Pinjam',
                price: 7000,
                quantity: 43,
                bonus: 0,
                tyunit: 'BV06',
              ),
              TransactionItem.fromData(
                name: 'Galon Bonus',
                price: 0,
                quantity: 9,
                bonus: 0,
                tyunit: 'BV07',
              ),
            ],
            total: 1000000,
          ),
        ];

        final result = StockApiService.reconcileWithAuditData(
          serverGroups: serverGroups,
          serverTransactions: serverTransactions,
          monitoringDaily: monitoringDaily,
        );

        expect(result.wasAdjusted, isTrue);
        expect(result.groups.length, 1);
        final galon = result.groups.first;
        expect(galon.stockAwal, 2453);
        expect(galon.totalTerjual, 2366);
        expect(galon.sisaStock, 87);
        expect(result.reconciledSisaByKelompok['GALON'], 87);
        expect(result.reconciledTerjualByTyunit['BV03'], 1211);
        expect(result.reconciledTerjualByTyunit['BV04'], 299);
      },
    );

    test(
      'mengabaikan antrean offline yang sudah masuk server (fingerprint sama) dan menghitung yang belum masuk',
      () {
        final serverGroups = [
          StockGroup(
            kelompok: 'GALON',
            displayName: 'Galon',
            unitName: 'Galon',
            stockAwal: 100,
            totalTerjual: 10,
            sisaStock: 90,
            jumlahProduk: 1,
            rincianProduk: [
              StockVariantDetail(
                tyunit: 'BV03',
                namaProduk: 'Galon Isi Saja',
                harga: 6000,
                terjual: 10,
              ),
            ],
          ),
        ];

        final monitoringDaily = [
          {
            'tanggal': '2026-12-01',
            'rincian': [
              {'kdklp': 'GALON', 'stok_tambahan': 100},
            ],
          },
        ];

        final serverTransactions = [
          _makeTrx(
            idTransaksi: 'Trx-20261202-0001',
            customerName: 'Warung Berkah',
            date: DateTime(2026, 12, 2, 8, 30, 0),
            items: [
              TransactionItem.fromData(
                name: 'Galon Isi Saja',
                price: 6000,
                quantity: 10,
                bonus: 0,
                tyunit: 'BV03',
              ),
            ],
            total: 60000,
          ),
        ];

        final offlinePending = [
          // Nota duplikat failover Supabase (ID berbeda, fingerprint identik) -> jangan dihitung lagi!
          _makeTrx(
            idTransaksi: 'Trx-20261202-0028',
            customerName: '  warung berkah ',
            date: DateTime(2026, 12, 2, 8, 30, 2),
            items: [
              TransactionItem.fromData(
                name: 'Galon Isi Saja',
                price: 6000,
                quantity: 10,
                bonus: 0,
                tyunit: 'BV03',
              ),
            ],
            total: 60000,
          ),
          // Nota offline murni yang belum ada di server -> harus ikut dihitung
          _makeTrx(
            idTransaksi: 'Trx-20261202-0029',
            customerName: 'Toko Baru',
            date: DateTime(2026, 12, 2, 9, 0, 0),
            items: [
              TransactionItem.fromData(
                name: 'Galon Isi Saja',
                price: 6000,
                quantity: 5,
                bonus: 0,
                tyunit: 'BV03',
              ),
            ],
            total: 30000,
          ),
        ];

        final pendingStock = [
          PendingStockEntry(
            id: 'PEND-1',
            timestamp: DateTime(2026, 12, 2, 9, 5),
            kdklp: 'GALON',
            jenisAksi: 'TAMBAH_PASOKAN',
            jumlah: 20,
          ),
        ];

        final result = StockApiService.reconcileWithAuditData(
          serverGroups: serverGroups,
          serverTransactions: serverTransactions,
          monitoringDaily: monitoringDaily,
          offlinePendingTransactions: offlinePending,
          pendingStockEntries: pendingStock,
        );

        final galon = result.groups.first;
        expect(galon.stockAwal, 120); // 100 + 20 pending masuk
        expect(galon.totalTerjual, 15); // 10 server + 5 offline baru (duplikat diabaikan)
        expect(galon.sisaStock, 105);
        expect(result.reconciledTerjualByTyunit['BV03'], 15);
      },
    );

    test(
      'menghormati mode reset shift (stockAwal != monTambahan) tanpa menimpa totalTerjual server',
      () {
        final serverGroups = [
          StockGroup(
            kelompok: 'GALON',
            displayName: 'Galon',
            unitName: 'Galon',
            stockAwal: 107, // sudah di-reset ke saldo shift hari ini
            totalTerjual: 14,
            sisaStock: 93,
            jumlahProduk: 1,
            rincianProduk: [
              StockVariantDetail(
                tyunit: 'BV03',
                namaProduk: 'Galon Isi Saja',
                harga: 6000,
                terjual: 14,
              ),
            ],
          ),
        ];

        final monitoringDaily = [
          {
            'tanggal': '2026-11-10',
            'rincian': [
              {'kdklp': 'GALON', 'stok_tambahan': 2453},
            ],
          },
        ];

        final result = StockApiService.reconcileWithAuditData(
          serverGroups: serverGroups,
          serverTransactions: const [],
          monitoringDaily: monitoringDaily,
        );

        final galon = result.groups.first;
        expect(galon.stockAwal, 107);
        expect(galon.totalTerjual, 14);
        expect(galon.sisaStock, 93);
        expect(result.wasAdjusted, isFalse);
      },
    );
  });

  group('OfflineSyncService.isSameTransaction', () {
    test('mengenali ID sama maupun failover Supabase dengan ID berbeda dalam <= 5 detik', () {
      final a = _makeTrx(
        idTransaksi: 'Trx-20261201-0001',
        customerName: 'Toko Jaya',
        date: DateTime(2026, 12, 1, 10, 15, 0),
        items: [
          TransactionItem.fromData(
            name: 'Galon Isi Saja',
            price: 6000,
            quantity: 9,
            bonus: 0,
            tyunit: 'BV03',
          ),
        ],
        total: 54000,
      );

      final sameFingerprintDiffId = _makeTrx(
        idTransaksi: 'Trx-20261201-0028',
        customerName: 'toko jaya',
        date: DateTime(2026, 12, 1, 10, 15, 4),
        items: [
          TransactionItem.fromData(
            name: 'Galon Isi Saja',
            price: 6000,
            quantity: 9,
            bonus: 0,
            tyunit: 'BV03',
          ),
        ],
        total: 54000,
      );

      final differentTime = _makeTrx(
        idTransaksi: 'Trx-20261201-0029',
        customerName: 'Toko Jaya',
        date: DateTime(2026, 12, 1, 10, 16, 0),
        items: [
          TransactionItem.fromData(
            name: 'Galon Isi Saja',
            price: 6000,
            quantity: 9,
            bonus: 0,
            tyunit: 'BV03',
          ),
        ],
        total: 54000,
      );

      expect(OfflineSyncService.isSameTransaction(a, sameFingerprintDiffId), isTrue);
      expect(OfflineSyncService.isSameTransaction(a, differentTime), isFalse);
    });
  });

  group('SupabaseSyncService.resolveUserIdForSupabaseTransaction', () {
    final users = [
      UserModel(
        id: 1,
        name: 'Admin',
        username: 'admin',
        email: 'admin@kencana.id',
        role: 'admin',
        isAdmin: true,
        canManageStock: true,
      ),
      UserModel(
        id: 2,
        name: 'Sales 1',
        username: 'sales1',
        email: 'sales1@kencana.id',
        role: 'sales',
        isAdmin: false,
        canManageStock: false,
      ),
    ];

    test('memetakan sales_name ke user_id yang benar saat failover Supabase tidak membawa user_id', () {
      expect(
        SupabaseSyncService.resolveUserIdForSupabaseTransaction(
          {'sales_name': 'Sales 1'},
          users,
          fallbackUserId: 1,
        ),
        2,
      );

      expect(
        SupabaseSyncService.resolveUserIdForSupabaseTransaction(
          {'user_id': 2, 'sales_name': 'Admin'},
          users,
          fallbackUserId: 1,
        ),
        2,
      );

      expect(
        SupabaseSyncService.resolveUserIdForSupabaseTransaction(
          {'sales_name': 'Sales Tidak Dikenal'},
          users,
          fallbackUserId: 1,
        ),
        1,
      );
    });
  });
}
