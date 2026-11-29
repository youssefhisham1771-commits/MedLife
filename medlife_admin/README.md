# MedLife Admin Panel

Independent Flutter administration application for the existing MedLife storefront.

The admin panel uses the existing Firebase project and existing Firestore collections. It does not create a replacement store or a separate database.

## Access model

- Super Admin access is granted through the Firebase Auth custom claim `medlifeSuperAdmin: true`.
- Staff access requires `medlifeRole: "staff"`, `medlifeStaffActive: true`, and explicit permissions in `medlifePermissions`.
- Staff account and permission changes are performed by trusted callable Cloud Functions.
- Order fulfillment changes use `setMedLifeOrderStatus`, which applies the permitted status transition and stock adjustment transactionally.
- Firestore rules and callable functions are the security boundary. Hiding a page or button in the UI is not authorization.

## Local development

From the repository root:

```powershell
cd medlife_admin
flutter pub get
flutter run -d chrome
```

The app uses the Firebase options in `lib/firebase_options.dart`, which point to the existing MedLife Firebase project.

For emulator-only development, run the Firebase emulators with project ID `demo-medlife` and start the app with:

```powershell
flutter run -d chrome --dart-define=USE_FIREBASE_EMULATORS=true
```

Do not use production data for emulator testing.

## Build the admin web app

From the repository root:

```powershell
cd medlife_admin
flutter pub get
flutter build web
cd ..
```

The build output is `medlife_admin/build/web`.

## Independent Firebase Hosting site

The root `firebase.json` contains two independent Hosting targets:

- `medlife` — existing customer storefront; its current site mapping and build directory are preserved.
- `medlife-admin` — administration web app, built from `medlife_admin/build/web`.

The `medlife-admin` target is mapped in the root `.firebaserc` to a Hosting site whose site ID is `medlife-admin`. Create that site once if it does not already exist:

```powershell
firebase hosting:sites:create medlife-admin --project my-store-cc10
```

Then, after building the admin web app, deploy only its Hosting target:

```powershell
firebase deploy --only hosting:medlife-admin --project my-store-cc10
```

The expected default Hosting URL is `https://medlife-admin.web.app` if that site ID is available.

After creating the site, add `medlife-admin.web.app` to Firebase Authentication's authorized domains if it is not already listed.

**Production safety:** deploying the admin Hosting target does not deploy Firestore rules or Cloud Functions. Those production changes must be reviewed and approved separately before the admin panel relies on them.
