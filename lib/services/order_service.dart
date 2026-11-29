import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:cloud_functions/cloud_functions.dart';

class OrderService {
  final FirebaseFirestore _firestore = FirebaseFirestore.instance;
  final FirebaseAuth _auth = FirebaseAuth.instance;
  final FirebaseFunctions _functions = FirebaseFunctions.instance;

  Future<void> placeOrder({
    required String name,
    required String phone,
    required String addressTitle,
    required String governorate,
    required String address,
    required List<Map<String, dynamic>> cart,
    required String promoCode,
  }) async {
    final user = _auth.currentUser;
    if (user == null) {
      throw Exception("User is not logged in");
    }

    // Only stable product IDs, selected sizes and quantities are sent.
    // Prices, totals, shipping and discount are calculated by the server.
    final items = cart.map((item) {
      final productId = item['productId']?.toString() ?? '';
      if (productId.isEmpty) {
        throw Exception("A cart item needs to be removed and re-added.");
      }
      return {
        'productId': productId,
        'size': item['size']?.toString() ?? '',
        'quantity': item['quantity'] ?? 1,
      };
    }).toList();

    final callable = _functions.httpsCallable('createCustomerOrder');
    await callable.call({
      'name': name,
      'phone': phone,
      'addressTitle': addressTitle,
      'governorate': governorate,
      'address': address,
      'promoCode': promoCode.trim(),
      'items': items,
    });

    // Clear the cart only after the server confirms order creation.
    final cartRef = _firestore.collection('users').doc(user.uid).collection('cart');
    final snapshot = await cartRef.get();
    final batch = _firestore.batch();
    for (final doc in snapshot.docs) {
      batch.delete(doc.reference);
    }
    if (snapshot.docs.isNotEmpty) {
      await batch.commit();
    }
  }
}
