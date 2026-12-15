/*
 * SPDX-FileCopyrightText: 2026 starsalwaysineyes
 * SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception
 */

#include "common/Settings.h"
#include "gui/dialogs/SettingsDialog.h"

#include <QDialogButtonBox>
#include <QGroupBox>
#include <QLineEdit>
#include <QPushButton>
#include <QTemporaryDir>
#include <QTest>
#include <QUuid>

class BluetoothSettingsTests : public QObject
{
  Q_OBJECT
private Q_SLOTS:
  void switchTransport()
  {
    QTemporaryDir dir;
    QVERIFY(dir.isValid());
    qputenv("XDG_CONFIG_HOME", dir.path().toUtf8());
    qputenv("XDG_STATE_HOME", dir.path().toUtf8());
    Settings::setValue(Settings::Core::CoreMode, Settings::CoreMode::Server);
    Settings::setValue(Settings::Client::RemoteHost, QStringLiteral("office.local:24900"));
    Settings::setValue(Settings::Core::Interface, QStringLiteral("192.0.2.10"));
    Settings::setValue(Settings::Security::TlsEnabled, false);
    Settings::setValue(Settings::Security::CheckPeers, false);
    QVERIFY(!Settings::isBluetoothEnabled());

    ServerConfig config;
    SettingsDialog server(nullptr, config);
    server.findChild<QGroupBox *>("groupBluetooth")->setChecked(true);
    server.findChild<QPushButton *>("btnBluetoothGenerate")->click();
    const auto id = server.findChild<QLineEdit *>("lineBluetoothService")->text();
    QVERIFY(!QUuid(id).isNull());
    server.findChild<QDialogButtonBox *>()->button(QDialogButtonBox::Save)->click();
    QCOMPARE(server.result(), QDialog::Accepted);
    QVERIFY(Settings::isBluetoothEnabled());
    QVERIFY(Settings::value(Settings::Security::TlsEnabled).toBool());
    QVERIFY(Settings::value(Settings::Security::CheckPeers).toBool());
    QCOMPARE(Settings::networkInterface(), QStringLiteral("127.0.0.1"));
    QCOMPARE(Settings::clientRemoteHost(), QStringLiteral("127.0.0.1"));

    Settings::setValue(Settings::Core::CoreMode, Settings::CoreMode::Client);
    SettingsDialog client(nullptr, config);
    QVERIFY(client.findChild<QPushButton *>("btnBluetoothGenerate")->isHidden());
    QCOMPARE(client.findChild<QLineEdit *>("lineBluetoothService")->text(), id);
    client.findChild<QGroupBox *>("groupBluetooth")->setChecked(false);
    client.findChild<QDialogButtonBox *>()->button(QDialogButtonBox::Save)->click();
    QCOMPARE(client.result(), QDialog::Accepted);
    QVERIFY(!Settings::isBluetoothEnabled());
    QCOMPARE(Settings::networkInterface(), QStringLiteral("192.0.2.10"));
    QCOMPARE(Settings::clientRemoteHost(), QStringLiteral("office.local:24900"));
    QCOMPARE(Settings::value(Settings::Core::BluetoothService).toString(), id);
  }
};

QTEST_MAIN(BluetoothSettingsTests)
#include "BluetoothSettingsTests.moc"
