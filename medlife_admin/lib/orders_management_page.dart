import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';

class OrdersManagementPage extends StatefulWidget {
  const OrdersManagementPage({super.key, required this.canUpdate, required this.canCreate});

  final bool canUpdate;
  final bool canCreate;

  @override
  State<OrdersManagementPage> createState() => _OrdersManagementPageState();
}

class _OrdersManagementPageState extends State<OrdersManagementPage> {
  static const statuses = ['pending', 'processing', 'shipped', 'delivered', 'cancelled'];
  final searchController = TextEditingController();
  String search = '';
  String selectedStatus = 'all';

  CollectionReference<Map<String, dynamic>> get orders =>
      FirebaseFirestore.instance.collection('orders');

  @override
  void dispose() {
    searchController.dispose();
    super.dispose();
  }

  double number(dynamic value) =>
      double.tryParse(value?.toString() ?? '') ?? 0;

  String money(dynamic value) =>
      'EGP ' + NumberFormat('#,##0.00').format(number(value));

  String date(dynamic value) {
    DateTime? parsed;
    if (value is Timestamp) {
      parsed = value.toDate();
    } else if (value is DateTime) {
      parsed = value;
    } else if (value is String) {
      parsed = DateTime.tryParse(value);
    }
    return parsed == null
        ? 'Date unavailable'
        : DateFormat('dd MMM yyyy • hh:mm a').format(parsed);
  }

  List<Map<String, dynamic>> itemsOf(dynamic value) {
    if (value is! List) return [];
    return value.whereType<Map>()
        .map((item) => Map<String, dynamic>.from(item)).toList();
  }

  void notifyUser(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> copyText(String value, String label) async {
    if (value.trim().isEmpty) {
      notifyUser('No ' + label + ' available.');
      return;
    }
    await Clipboard.setData(ClipboardData(text: value));
    notifyUser(label + ' copied.');
  }

  Future<void> createOrder() async {
    final result = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const _AdminOrderCreator(),
    );
    if (result == true && mounted) notifyUser('Order created successfully.');
  }

  List<String> nextStatusesFor(String current) => switch (current) {
    'pending' => const ['processing', 'cancelled'],
    'processing' => const ['shipped', 'delivered', 'cancelled'],
    'shipped' => const ['delivered', 'cancelled'],
    _ => const <String>[],
  };

  Future<void> changeStatus(
    QueryDocumentSnapshot<Map<String, dynamic>> order,
    String next,
  ) async {
    if (!widget.canUpdate) return;
    final current = (order.data()['status'] ?? 'pending').toString().toLowerCase();
    if (!nextStatusesFor(current).contains(next)) {
      notifyUser('This order cannot move from ' + current.toUpperCase() +
          ' to ' + next.toUpperCase() + '.');
      return;
    }

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Update order status?'),
        content: Text(
          'Change ' + (order.data()['orderNumber'] ?? order.id).toString() +
          ' from ' + current.toUpperCase() + ' to ' + next.toUpperCase() + '?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Confirm'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    try {
      await FirebaseFunctions.instance
          .httpsCallable('setMedLifeOrderStatus')
          .call({'orderId': order.id, 'status': next});
      notifyUser('Order status updated.');
    } on FirebaseFunctionsException catch (error) {
      notifyUser('Could not update order (' + error.code + '): ' +
          (error.message ?? 'Unknown error'));
    } catch (error) {
      notifyUser('Could not update order: ' + error.toString());
    }
  }

  void showDetails(QueryDocumentSnapshot<Map<String, dynamic>> order) {
    final data = order.data();
    final items = itemsOf(data['items']);
    final subtotal = items.fold<double>(0, (sum, item) {
      final quantity = number(item['quantity']) == 0 ? 1 : number(item['quantity']);
      return sum + number(item['price']) * quantity;
    });
    final address = [
      data['addressTitle'],
      data['governorate'],
      data['address'],
    ].where((part) => part != null && part.toString().trim().isNotEmpty).join(' • ');

    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text((data['orderNumber'] ?? order.id).toString()),
        content: SizedBox(
          width: 600,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                detailLine('Customer', (data['name'] ?? 'Unknown').toString()),
                if ((data['email'] ?? '').toString().trim().isNotEmpty)
                  detailLine('Email', data['email'].toString(),
                    trailing: IconButton(
                      tooltip: 'Copy email',
                      onPressed: () => copyText(data['email'].toString(), 'Email'),
                      icon: const Icon(Icons.copy_outlined),
                    )),
                detailLine('Phone', (data['phone'] ?? 'Not provided').toString(),
                  trailing: IconButton(
                    tooltip: 'Copy phone',
                    onPressed: () => copyText((data['phone'] ?? '').toString(), 'Phone'),
                    icon: const Icon(Icons.copy_outlined),
                  )),
                detailLine('Order date', date(data['orderedAt'])),
                detailLine('Status', (data['status'] ?? 'pending').toString().toUpperCase()),
                detailLine('Address', address.isEmpty ? 'Not provided' : address,
                  trailing: IconButton(
                    tooltip: 'Copy delivery address',
                    onPressed: () => copyText(address, 'Delivery address'),
                    icon: const Icon(Icons.copy_outlined),
                  )),
                const Divider(height: 28),
                Text('Items (' + items.length.toString() + ')',
                  style: Theme.of(dialogContext).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold)),
                if (items.isEmpty)
                  const Padding(padding: EdgeInsets.symmetric(vertical: 12),
                    child: Text('No item details were saved with this order.')),
                ...items.map((item) {
                  final quantity = number(item['quantity']) == 0 ? 1 : number(item['quantity']);
                  return ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text((item['name'] ?? 'Product').toString()),
                    subtitle: Text('Size: ' + (item['size'] ?? '—').toString() +
                      ' • Qty: ' + quantity.toStringAsFixed(0)),
                    trailing: Text(money(number(item['price']) * quantity)),
                  );
                }),
                const Divider(height: 28),
                detailLine('Subtotal (items)', money(subtotal)),
                detailLine('Shipping', money(data['shipping'])),
                detailLine('Discount', money(data['discount'])),
                detailLine('Total', money(data['total']), emphasized: true),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Close'),
          ),
          FilledButton.icon(
            onPressed: () => copyText(order.id, 'Order ID'),
            icon: const Icon(Icons.copy, size: 18),
            label: const Text('Copy order ID'),
          ),
        ],
      ),
    );
  }

  Widget detailLine(String label, String value,
      {Widget? trailing, bool emphasized = false}) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(width: 125, child: Text(label,
            style: Theme.of(context).textTheme.bodySmall)),
          Expanded(child: Text(value,
            style: emphasized ? const TextStyle(fontWeight: FontWeight.bold, fontSize: 16) : null)),
          if (trailing != null) trailing,
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 22, 24, 12),
          child: Column(
            children: [
              if (widget.canCreate) ...[
                Align(
                  alignment: Alignment.centerRight,
                  child: FilledButton.icon(
                    onPressed: createOrder,
                    icon: const Icon(Icons.add_shopping_cart),
                    label: const Text('Create Order'),
                  ),
                ),
                const SizedBox(height: 10),
              ],
              TextField(
                controller: searchController,
                onChanged: (value) => setState(() => search = value.trim().toLowerCase()),
                decoration: InputDecoration(
                  prefixIcon: const Icon(Icons.search),
                  hintText: 'Search order number, customer, phone or ID',
                  suffixIcon: search.isEmpty ? null : IconButton(
                    onPressed: () {
                      searchController.clear();
                      setState(() => search = '');
                    },
                    icon: const Icon(Icons.close),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              SizedBox(
                height: 42,
                child: ListView(
                  scrollDirection: Axis.horizontal,
                  children: ['all', ...statuses].map((value) => Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ChoiceChip(
                      label: Text(value.toUpperCase()),
                      selected: selectedStatus == value,
                      onSelected: (_) => setState(() => selectedStatus = value),
                    ),
                  )).toList(),
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
            stream: orders.orderBy('orderedAt', descending: true).snapshots(),
            builder: (context, snapshot) {
              if (snapshot.hasError) {
                debugPrint('ORDERS PAGE FIRESTORE ERROR: ${snapshot.error}');
                return Center(child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: SelectableText(
                    'Unable to load orders: ${snapshot.error}',
                    textAlign: TextAlign.center,
                  ),
                ));
              }
              if (!snapshot.hasData) return const Center(child: CircularProgressIndicator());

              final all = snapshot.data!.docs;
              final counts = <String, int>{
                for (final status in statuses)
                  status: all.where((doc) =>
                    (doc.data()['status'] ?? 'pending').toString().toLowerCase() == status).length,
              };
              final filtered = all.where((doc) {
                final data = doc.data();
                final status = (data['status'] ?? 'pending').toString().toLowerCase();
                final text = [
                  doc.id, data['orderNumber'], data['name'], data['phone']
                ].whereType<Object>().join(' ').toLowerCase();
                return (selectedStatus == 'all' || status == selectedStatus) &&
                  (search.isEmpty || text.contains(search));
              }).toList();

              return Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(24, 0, 24, 14),
                    child: Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        countChip('All', all.length),
                        for (final status in statuses)
                          countChip(status, counts[status] ?? 0),
                      ],
                    ),
                  ),
                  Expanded(
                    child: filtered.isEmpty
                      ? Center(child: Text(all.isEmpty
                          ? 'No orders have been received yet.'
                          : 'No orders match your search or filter.'))
                      : ListView.separated(
                          padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
                          itemCount: filtered.length,
                          separatorBuilder: (_, __) => const SizedBox(height: 10),
                          itemBuilder: (context, index) {
                            final order = filtered[index];
                            final data = order.data();
                            final orderItems = itemsOf(data['items']);
                            final status = (data['status'] ?? 'pending').toString().toLowerCase();
                            final number = (data['orderNumber'] ?? '#' + order.id).toString();
                            return Card(
                              child: Padding(
                                padding: const EdgeInsets.all(16),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Row(
                                      children: [
                                        Expanded(child: Text(number,
                                          style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w800))),
                                        statusPill(status),
                                        if (widget.canUpdate && nextStatusesFor(status).isNotEmpty)
                                          PopupMenuButton<String>(
                                            tooltip: 'Change status',
                                            onSelected: (value) => changeStatus(order, value),
                                            itemBuilder: (_) => nextStatusesFor(status).map((value) =>
                                              PopupMenuItem<String>(
                                                value: value,
                                                child: Text('Set ' + value.toUpperCase()),
                                              )).toList(),
                                          ),
                                      ],
                                    ),
                                    const SizedBox(height: 8),
                                    Text((data['name'] ?? 'Unknown customer').toString(),
                                      style: const TextStyle(fontWeight: FontWeight.w600)),
                                    const SizedBox(height: 3),
                                    Text((data['phone'] ?? 'No phone').toString(),
                                      style: Theme.of(context).textTheme.bodySmall),
                                    const SizedBox(height: 8),
                                    Wrap(
                                      spacing: 14,
                                      runSpacing: 6,
                                      children: [
                                        meta(Icons.shopping_bag_outlined, orderItems.length.toString() + ' item(s)'),
                                        meta(Icons.calendar_today_outlined, date(data['orderedAt'])),
                                        meta(Icons.payments_outlined, money(data['total'])),
                                      ],
                                    ),
                                    if ((data['governorate'] ?? '').toString().isNotEmpty ||
                                        (data['address'] ?? '').toString().isNotEmpty) ...[
                                      const SizedBox(height: 8),
                                      meta(Icons.location_on_outlined,
                                        [data['governorate'], data['address']]
                                          .where((part) => part != null && part.toString().trim().isNotEmpty)
                                          .join(' • ')),
                                    ],
                                    const SizedBox(height: 8),
                                    Align(
                                      alignment: Alignment.centerRight,
                                      child: TextButton.icon(
                                        onPressed: () => showDetails(order),
                                        icon: const Icon(Icons.receipt_long_outlined),
                                        label: const Text('View full details'),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            );
                          },
                        ),
                  ),
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  Widget countChip(String label, int count) => Chip(
    label: Text(label.toUpperCase() + '  ' + count.toString()),
    visualDensity: VisualDensity.compact,
  );

  Widget meta(IconData icon, String text) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Icon(icon, size: 15, color: Colors.grey),
      const SizedBox(width: 5),
      Text(text, style: Theme.of(context).textTheme.bodySmall),
    ],
  );

  Widget statusPill(String status) {
    final color = switch (status) {
      'delivered' => Colors.green,
      'cancelled' => Colors.red,
      'processing' => Colors.deepPurple,
      'shipped' => Colors.blue,
      _ => Colors.orange,
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: color.withValues(alpha: .12),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Text(status.toUpperCase(), style: TextStyle(
        color: color, fontSize: 11, fontWeight: FontWeight.bold)),
    );
  }
}

class _AdminOrderCreator extends StatefulWidget {
  const _AdminOrderCreator();

  @override
  State<_AdminOrderCreator> createState() => _AdminOrderCreatorState();
}

class _AdminOrderCreatorState extends State<_AdminOrderCreator> {
  final formKey = GlobalKey<FormState>();
  final name = TextEditingController();
  final email = TextEditingController();
  final phone = TextEditingController();
  final addressTitle = TextEditingController(text: 'Home');
  final governorate = TextEditingController();
  final address = TextEditingController();
  final shippingController = TextEditingController(text: '0');
  final discountController = TextEditingController(text: '0');
  final quantityController = TextEditingController(text: '1');

  List<QueryDocumentSnapshot<Map<String, dynamic>>> customers = [];
  List<QueryDocumentSnapshot<Map<String, dynamic>>> products = [];
  String customerId = 'manual';
  String? productId;
  String size = 'One Size';
  final List<Map<String, dynamic>> items = [];
  bool loading = true;
  bool saving = false;
  String? loadError;

  double number(dynamic value) => double.tryParse(value?.toString() ?? '') ?? 0;
  double get subtotal => items.fold<double>(0, (sum, item) => sum + number(item['price']) * number(item['quantity']));
  double get shipping => number(shippingController.text);
  double get discount => number(discountController.text);
  double get total => (subtotal + shipping - discount).clamp(0, double.infinity).toDouble();

  QueryDocumentSnapshot<Map<String, dynamic>>? get selectedProduct {
    for (final doc in products) {
      if (doc.id == productId) return doc;
    }
    return null;
  }

  List<String> get sizes {
    final raw = selectedProduct?.data()['sizes'];
    if (raw is List) {
      final values = raw.map((v) => v.toString()).where((v) => v.trim().isNotEmpty).toList();
      if (values.isNotEmpty) return values;
    }
    return const ['One Size'];
  }

  @override
  void initState() {
    super.initState();
    loadOptions();
  }

  Future<void> loadOptions() async {
    try {
      final userSnap = await FirebaseFirestore.instance.collection('users').get();
      final productSnap = await FirebaseFirestore.instance.collection('Products').get();
      if (!mounted) return;
      customers = userSnap.docs.where((doc) {
        final d = doc.data();
        final role = (d['role'] ?? '').toString().toLowerCase();
        final medRole = (d['medlifeRole'] ?? '').toString().toLowerCase();
        return role != 'admin' && role != 'super_admin' &&
            medRole != 'admin' && medRole != 'super_admin' && medRole != 'staff' &&
            d['medlifeSuperAdmin'] != true && d['isAdmin'] != true;
      }).toList();
      products = productSnap.docs;
      productId = products.isEmpty ? null : products.first.id;
      size = sizes.first;
      setState(() => loading = false);
    } catch (e) {
      if (mounted) setState(() { loading = false; loadError = e.toString(); });
    }
  }

  void selectCustomer(String? value) {
    if (value == null) return;
    setState(() {
      customerId = value;
      if (value == 'manual') {
        name.clear(); email.clear(); phone.clear();
      } else {
        final matches = customers.where((doc) => doc.id == value);
        if (matches.isNotEmpty) {
          final d = matches.first.data();
          name.text = (d['name'] ?? '').toString();
          email.text = (d['email'] ?? '').toString();
          phone.text = (d['phone'] ?? '').toString();
        }
      }
    });
  }

  void addItem() {
    final doc = selectedProduct;
    final qty = int.tryParse(quantityController.text.trim());
    if (doc == null || qty == null || qty < 1) return;
    final d = doc.data();
    final imgs = d['images'] is List ? d['images'] as List : const [];
    setState(() {
      items.add({
        'name': (d['name'] ?? 'Product').toString(),
        'price': number(d['price']),
        'quantity': qty,
        'image': imgs.isNotEmpty ? imgs.first.toString() : (d['image'] ?? '').toString(),
        'size': size,
      });
      quantityController.text = '1';
    });
  }

  Future<void> saveOrder() async {
    if (saving || !formKey.currentState!.validate()) return;
    if (items.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Add at least one product.')));
      return;
    }
    if (discount > subtotal) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Discount cannot exceed subtotal.')));
      return;
    }
    final admin = FirebaseAuth.instance.currentUser;
    if (admin == null) return;
    setState(() => saving = true);
    try {
      final stamp = DateTime.now().millisecondsSinceEpoch;
      await FirebaseFirestore.instance.collection('orders').add({
        'userId': customerId == 'manual' ? '' : customerId,
        'name': name.text.trim(),
        'email': email.text.trim(),
        'phone': phone.text.trim(),
        'addressTitle': addressTitle.text.trim(),
        'governorate': governorate.text.trim(),
        'address': address.text.trim(),
        'items': items.map((item) => Map<String, dynamic>.from(item)).toList(),
        'shipping': shipping,
        'discount': discount,
        'total': total,
        'status': 'pending',
        'orderedAt': FieldValue.serverTimestamp(),
        'deliveredAt': null,
        'orderNumber': '#ORD-$stamp',
        'createdByAdmin': true,
      });
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not create order: $e')));
        setState(() => saving = false);
      }
    }
  }

  @override
  void dispose() {
    name.dispose(); email.dispose(); phone.dispose(); addressTitle.dispose();
    governorate.dispose(); address.dispose(); shippingController.dispose();
    discountController.dispose(); quantityController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Create Order'),
    content: SizedBox(
      width: 680,
      child: loading
          ? const SizedBox(height: 220, child: Center(child: CircularProgressIndicator()))
          : loadError != null
              ? SizedBox(height: 220, child: Center(child: SelectableText('Could not load customers/products.\n$loadError')))
              : Form(
                  key: formKey,
                  child: SingleChildScrollView(
                    child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                      DropdownButtonFormField<String>(
                        value: customerId,
                        decoration: const InputDecoration(labelText: 'Customer'),
                        items: [
                          const DropdownMenuItem(value: 'manual', child: Text('Manual / test customer (not linked)')),
                          ...customers.map((doc) => DropdownMenuItem(value: doc.id, child: Text((doc.data()['name'] ?? doc.data()['email'] ?? doc.id).toString(), overflow: TextOverflow.ellipsis))),
                        ],
                        onChanged: selectCustomer,
                      ),
                      const SizedBox(height: 8),
                      TextFormField(controller: name, decoration: const InputDecoration(labelText: 'Customer name'), validator: (v) => (v ?? '').trim().isEmpty ? 'Required' : null),
                      const SizedBox(height: 8),
                      TextFormField(controller: email, decoration: const InputDecoration(labelText: 'Email (optional)'), keyboardType: TextInputType.emailAddress),
                      const SizedBox(height: 8),
                      TextFormField(controller: phone, decoration: const InputDecoration(labelText: 'Phone'), keyboardType: TextInputType.phone, validator: (v) => (v ?? '').trim().isEmpty ? 'Required' : null),
                      const SizedBox(height: 8),
                      TextFormField(controller: addressTitle, decoration: const InputDecoration(labelText: 'Address title'), validator: (v) => (v ?? '').trim().isEmpty ? 'Required' : null),
                      const SizedBox(height: 8),
                      TextFormField(controller: governorate, decoration: const InputDecoration(labelText: 'Governorate'), validator: (v) => (v ?? '').trim().isEmpty ? 'Required' : null),
                      const SizedBox(height: 8),
                      TextFormField(controller: address, minLines: 2, maxLines: 3, decoration: const InputDecoration(labelText: 'Full delivery address'), validator: (v) => (v ?? '').trim().isEmpty ? 'Required' : null),
                      const Divider(height: 26),
                      Text('Products', style: Theme.of(context).textTheme.titleMedium),
                      if (products.isEmpty) const Text('No products found in Products collection.'),
                      if (products.isNotEmpty) ...[
                        DropdownButtonFormField<String>(
                          value: productId,
                          isExpanded: true,
                          decoration: const InputDecoration(labelText: 'Product'),
                          items: products.map((doc) => DropdownMenuItem(value: doc.id, child: Text('${doc.data()['name'] ?? 'Product'} • EGP ${number(doc.data()['price']).toStringAsFixed(2)}', overflow: TextOverflow.ellipsis))).toList(),
                          onChanged: (v) => setState(() { productId = v; size = sizes.first; }),
                        ),
                        const SizedBox(height: 8),
                        Row(children: [
                          Expanded(child: DropdownButtonFormField<String>(
                            value: sizes.contains(size) ? size : sizes.first,
                            decoration: const InputDecoration(labelText: 'Size'),
                            items: sizes.map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(),
                            onChanged: (v) => setState(() => size = v ?? sizes.first),
                          )),
                          const SizedBox(width: 8),
                          SizedBox(width: 95, child: TextField(controller: quantityController, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'Qty'))),
                          const SizedBox(width: 8),
                          FilledButton(onPressed: addItem, child: const Text('Add')),
                        ]),
                      ],
                      if (items.isNotEmpty) ...items.asMap().entries.map((entry) {
                        final i = entry.key; final item = entry.value;
                        return ListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text(item['name'].toString()),
                          subtitle: Text('Size: ${item['size']} • Qty: ${item['quantity']}'),
                          trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                            Text('EGP ${(number(item['price']) * number(item['quantity'])).toStringAsFixed(2)}'),
                            IconButton(onPressed: () => setState(() => items.removeAt(i)), icon: const Icon(Icons.delete_outline)),
                          ]),
                        );
                      }),
                      const Divider(height: 26),
                      Row(children: [
                        Expanded(child: TextFormField(controller: shippingController, keyboardType: const TextInputType.numberWithOptions(decimal: true), decoration: const InputDecoration(labelText: 'Shipping EGP'), onChanged: (_) => setState(() {}), validator: (v) => number(v) < 0 ? 'Must be ≥ 0' : null)),
                        const SizedBox(width: 10),
                        Expanded(child: TextFormField(controller: discountController, keyboardType: const TextInputType.numberWithOptions(decimal: true), decoration: const InputDecoration(labelText: 'Discount EGP'), onChanged: (_) => setState(() {}), validator: (v) => number(v) < 0 ? 'Must be ≥ 0' : null)),
                      ]),
                      const SizedBox(height: 12),
                      Align(alignment: Alignment.centerRight, child: Text('Subtotal: EGP ${subtotal.toStringAsFixed(2)}\nTotal: EGP ${total.toStringAsFixed(2)}', textAlign: TextAlign.right, style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold))),
                      const SizedBox(height: 8),
                      const Text('New orders start as PENDING. Manual customers are not linked to a storefront account.', style: TextStyle(fontSize: 12, color: Colors.grey)),
                    ]),
                  ),
                ),
    ),
    actions: [
      TextButton(onPressed: saving ? null : () => Navigator.pop(context, false), child: const Text('Cancel')),
      FilledButton.icon(onPressed: saving ? null : saveOrder, icon: const Icon(Icons.check), label: Text(saving ? 'Saving…' : 'Create Order')),
    ],
  );
}
