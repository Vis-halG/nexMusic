import 'package:sqflite_common_ffi/sqflite_ffi.dart';

DatabaseFactory desktopDatabaseFactory() {
  sqfliteFfiInit();
  return databaseFactoryFfi;
}
