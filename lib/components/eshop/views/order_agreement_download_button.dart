import 'package:file_saver/file_saver.dart';
import 'package:material_ui/material_ui.dart';

import '../../_shared/async_download_button.dart';
import '../../features/features_strings.dart';
import '../db_orders.dart';

class OrderAgreementDownloadButton extends StatelessWidget {
  const OrderAgreementDownloadButton({
    super.key,
    required this.orderId,
    required this.orderSymbol,
    this.iconOnly = false,
    this.enabled = true,
  });

  final int orderId;
  final String? orderSymbol;
  final bool iconOnly;
  final bool enabled;

  Future<void> _download() async {
    final bytes = await DbOrders.downloadContractPdf(orderId);
    if (bytes == null) throw StateError('Agreement PDF unavailable');
    await FileSaver.instance.saveFile(
      name: 'smlouva-${orderSymbol ?? orderId}',
      bytes: bytes,
      fileExtension: 'pdf',
      mimeType: MimeType.pdf,
    );
  }

  @override
  Widget build(BuildContext context) => AsyncDownloadButton(
    label: FeaturesStrings.downloadContract,
    loadingLabel: FeaturesStrings.generatingContract,
    onDownload: enabled ? _download : null,
    iconOnly: iconOnly,
  );
}
