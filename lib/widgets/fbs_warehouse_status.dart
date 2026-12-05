import 'package:ell_tall_market/models/product_model.dart';
import 'package:ell_tall_market/services/merchant_store_scope.dart';
import 'package:flutter/material.dart';

class FbsWarehouseStatus extends StatelessWidget {
  const FbsWarehouseStatus({super.key, this.product});

  final ProductModel? product;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final stock = product?.stockQuantity;
    final code = product?.warehouseCode?.trim();
    final lowStock =
        stock != null && stock <= MerchantStoreScope.lowStockThreshold;
    final empty = stock != null && stock <= 0;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Badge(
              label: const Text('FBS'),
              backgroundColor: colors.primaryContainer,
              textColor: colors.onPrimaryContainer,
            ),
            Text('مخزون المستودع: ${stock ?? 0}'),
            if (lowStock)
              Badge(
                label: Text(empty ? 'نفد المخزون' : 'مخزون منخفض'),
                backgroundColor: empty
                    ? colors.errorContainer
                    : Colors.amber.shade100,
                textColor: empty
                    ? colors.onErrorContainer
                    : Colors.brown.shade900,
              ),
          ],
        ),
        Text(
          'كود المستودع: ${code == null || code.isEmpty ? "بانتظار المستودع" : code}',
          style: Theme.of(context).textTheme.bodySmall,
        ),
      ],
    );
  }
}
