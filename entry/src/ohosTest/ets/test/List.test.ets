/**
 * 用例集登记。
 *
 * 新增测试文件后必须在这里登记，否则用例不会被执行 —— Hypium 不会自动发现
 * 目录下的文件，这一点和很多测试框架不同，容易漏。
 */

import configServiceTest from './ConfigService.test';
import auditServiceTest from './AuditService.test';
import sessionServiceTest from './SessionService.test';
import mockSanityTest from './MockSanity.test';

export default function testsuite(): void {
  configServiceTest();
  auditServiceTest();
  sessionServiceTest();
  mockSanityTest();
}
