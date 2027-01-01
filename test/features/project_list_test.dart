import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:audit_management_app_frontend/core/services/api_service.dart';
import 'package:audit_management_app_frontend/features/audit_plan/services/audit_plan_service.dart';

class _Api extends ApiService {
  _Api(super.ref, super.preferences, this.answers);

  final Map<String, Object> answers;
  final asked = <String>[];

  @override
  Future<dynamic> get(String path, {Map<String, dynamic>? queryParameters}) async {
    asked.add(path);
    final answer = answers[path];
    if (answer is Exception) throw answer;
    return answer;
  }
}

const _lead = {
  'id': 'lead-9',
  'company_name': 'New Customer',
  'project_location': 'Chakan',
};
const _project = {'id': 'p-1', 'name': 'Old Project', 'location': 'Pune'};

void main() {
  Future<_Api> api(Map<String, Object> answers) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    late _Api made;
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWith((ref) => made = _Api(ref, prefs, answers)),
      ],
    );
    addTearDown(container.dispose);
    container.read(apiServiceProvider);
    return made;
  }

  test('a project that was just won can be chosen', () async {
    final server = await api({
      '/won-leads': {
        'success': true,
        'data': [_lead],
        'count': 1,
      },
    });
    final projects = await AuditPlanService(server).getProjects();
    expect(server.asked, ['/won-leads'], reason: 'the own server, once');
    expect(projects.single.id, 'lead-9');
    expect(projects.single.name, 'New Customer');
    expect(projects.single.location, 'Chakan');
  });

  test('an organisation without won leads gets its own projects', () async {
    final server = await api({
      '/won-leads': {'success': true, 'data': <Object>[], 'count': 0},
      '/projects': {
        'data': [_project],
      },
    });
    final projects = await AuditPlanService(server).getProjects();
    expect(projects.single.name, 'Old Project');
  });

  test('when the won leads cannot be read, the known projects are there', () async {
    final server = await api({
      '/won-leads': const ApiException(message: 'Down', statusCode: 500),
      '/projects': {
        'data': [_project],
      },
    });
    final projects = await AuditPlanService(server).getProjects();
    expect(projects.single.name, 'Old Project');
  });
}
