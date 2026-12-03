import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:godigital_portal/services/authenticated_http.dart' as http;
import 'package:provider/provider.dart';
import '../../layouts/admin_layout.dart';
import '../../services/api_config.dart';
import '../../services/auth_service.dart';

class BdopClientsScreen extends StatefulWidget { const BdopClientsScreen({super.key}); @override State<BdopClientsScreen> createState()=>_BdopClientsScreenState(); }
enum _Tab { available, total, mine, today, followups, onboarding, rejected }
class _BdopClientsScreenState extends State<BdopClientsScreen> {
  static const blue=Color(0xFF075BE8), navy=Color(0xFF102957), muted=Color(0xFF64748B), line=Color(0xFFDCE6F8);
  List<Map<String,dynamic>> clients=[]; Map<String,dynamic> summary={}; _Tab tab=_Tab.available; bool loading=true; String? error, query; DateTime selectedDate=DateUtils.dateOnly(DateTime.now());
  Map<String,String> get headers=>{'Content-Type':'application/json','Authorization':'Bearer ${context.read<AuthService>().token}'};
<<<<<<< HEAD
  @override void initState(){super.initState();load();_refreshTimer=Timer.periodic(const Duration(seconds:30),(_)=>load());}
  @override void dispose(){_refreshTimer?.cancel();super.dispose();}
  Future<void> load() async { if(mounted)setState(()=>loading=true); try { final r=await Future.wait([http.get(Uri.parse('${ApiConfig.baseUrl}/bdop-clients'),headers:headers),http.get(Uri.parse('${ApiConfig.baseUrl}/bdop-clients/dashboard'),headers:headers)]); if(r.any((x)=>x.statusCode!=200))throw Exception('Unable to load BDOP workspace'); final a=jsonDecode(r[0].body),b=jsonDecode(r[1].body); if(!mounted)return; setState((){clients=List<Map<String,dynamic>>.from(a['data']??[]);summary=Map<String,dynamic>.from(b['summary']??{});activity=List<Map<String,dynamic>>.from(b['activity']??[]);todayFollowups=List<Map<String,dynamic>>.from(b['followups']??[]);loading=false;}); }catch(e){if(mounted)setState((){error='$e';loading=false;});}}
  // mysql2 can serialise aggregate values as strings (for example "30").
  // Parse both JSON numbers and strings so the dashboard never throws during
  // its first rebuild.
  int n(String k)=>summary[k] is num ? (summary[k] as num).toInt() : int.tryParse('${summary[k]??0}')??0;
  bool sameDay(dynamic s){final d=DateTime.tryParse('$s')?.toLocal(),now=DateTime.now();return d!=null&&d.year==now.year&&d.month==now.month&&d.day==now.day;}
  List<Map<String,dynamic>> get shown=>clients.where((c){final s='${c['status']}';final ok=switch(tab){_Tab.available=>s=='AVAILABLE' && c['is_eligible'] != 0 && c['is_eligible'] != false,_Tab.mine=>c['claimed_by']!=null,_Tab.today=>sameDay(c['claimed_at']),_Tab.followups=>c['next_followup']!=null,_Tab.onboarding=>s=='ACCEPTED'||s=='ONBOARDED',_Tab.rejected=>s=='REJECTED'};return ok&&('${c['company_name']} ${c['contact_person']} ${c['industry']}'.toLowerCase().contains(query??''));}).toList();
=======
  @override void initState(){super.initState();load();}
  String get selectedDateKey => '${selectedDate.year.toString().padLeft(4, '0')}-${selectedDate.month.toString().padLeft(2, '0')}-${selectedDate.day.toString().padLeft(2, '0')}';
  Future<void> load() async { if(mounted)setState(()=>loading=true); try { final dashboard=Uri.parse('${ApiConfig.baseUrl}/bdop-clients/dashboard').replace(queryParameters:{'date':selectedDateKey}); final r=await Future.wait([http.get(Uri.parse('${ApiConfig.baseUrl}/bdop-clients'),headers:headers),http.get(dashboard,headers:headers)]); if(r.any((x)=>x.statusCode!=200))throw Exception('Unable to load BDOP workspace'); final a=jsonDecode(r[0].body),b=jsonDecode(r[1].body); if(!mounted)return; setState((){clients=List<Map<String,dynamic>>.from(a['data']??[]);summary=Map<String,dynamic>.from(b['summary']??{});loading=false;}); }catch(e){if(mounted)setState((){error='$e';loading=false;});}}
  // MySQL aggregate values can arrive as either a JSON number or a numeric
  // string (for example, "27").  Accept both so an otherwise valid BDOP
  // response cannot crash the whole workspace dashboard.
  int n(String k) {
    final value = summary[k];
    if (value is num) return value.toInt();
    return int.tryParse(value?.toString() ?? '') ?? 0;
  }
  bool sameDay(dynamic s){final d=DateTime.tryParse('$s')?.toLocal();return d!=null&&DateUtils.isSameDay(d,selectedDate);}
  String stageOf(Map<String,dynamic> c)=>'${c['client_stage']??c['bdop_lifecycle_status']??c['bdop_status']??''}'.toUpperCase();
  List<Map<String,dynamic>> get shown=>clients.where((c){final s='${c['status']}';final ok=switch(tab){_Tab.available=>s=='AVAILABLE' && c['is_eligible'] != 0 && c['is_eligible'] != false,_Tab.total=>true,_Tab.mine=>c['claimed_by']!=null&&sameDay(c['claimed_at']),_Tab.today=>sameDay(c['claimed_at']),_Tab.followups=>sameDay(c['next_followup']),_Tab.onboarding=>(s=='ACCEPTED'||s=='ONBOARDED')&&sameDay(c['accepted_at']??c['onboarded_at']),_Tab.rejected=>s=='REJECTED'&&sameDay(c['rejected_at'])};return ok&&('${c['company_name']} ${c['contact_person']} ${c['industry']}'.toLowerCase().contains(query??''));}).toList();
>>>>>>> ee245cc1b6e4640b9062e7666ced167d96fe765e
  Future<void> post(String path,[Map<String,dynamic>? body]) async {final r=await http.post(Uri.parse('${ApiConfig.baseUrl}/bdop-clients/$path'),headers:headers,body:body==null?null:jsonEncode(body));final b=jsonDecode(r.body);if(r.statusCode>=300||b['success']!=true)throw Exception(b['message']??'Update failed');}
  Future<void> selectDate(DateTime value) async {
    setState(() => selectedDate = DateUtils.dateOnly(value));
    await load();
  }
  void snack(String s,{bool bad=false})=>ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(s),backgroundColor:bad?Colors.red:const Color(0xFF078B57)));
  Future<void> run(Future<void> Function() fn,String s)async{try{await fn();if(!mounted)return;snack(s);load();}catch(e){if(mounted)snack('$e'.replaceFirst('Exception: ',''),bad:true);}}
  @override Widget build(BuildContext context){final mobile=MediaQuery.sizeOf(context).width<760;return AdminLayout(pageTitle:'BDOP Clients',currentRoute:'/bdop-clients',onSearch:(v)=>setState(()=>query=v.toLowerCase()),child:Padding(padding:EdgeInsets.all(mobile?14:24),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[header(),const SizedBox(height:12),notice(),const SizedBox(height:14),kpis(mobile),const SizedBox(height:22),if(loading)const Center(child:Padding(padding:EdgeInsets.all(80),child:CircularProgressIndicator()))else if(error!=null)empty(error!)else content()])));}
  Widget header() => Container(
    width: double.infinity,
    padding: const EdgeInsets.all(26),
    decoration: BoxDecoration(
      gradient: const LinearGradient(
        colors: [Color(0xFF003B95), Color(0xFF0052CC), Color(0xFF1267E8)],
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
      ),
      borderRadius: BorderRadius.circular(24),
      boxShadow: [BoxShadow(color: blue.withValues(alpha: .20), blurRadius: 26, offset: const Offset(0, 12))],
    ),
    child: Row(children: [
      const Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('BDOP CLIENT MANAGEMENT CENTER', style: TextStyle(color: Color(0xFFBFD5FF), fontSize: 10, letterSpacing: 1.2, fontWeight: FontWeight.w900)),
        SizedBox(height: 7),
        Text('BDOP Client Management', style: TextStyle(fontSize: 25, fontWeight: FontWeight.w900, color: Colors.white)),
        SizedBox(height: 5),
        Text('Claim new clients, manage conversations and track follow-ups.', style: TextStyle(color: Color(0xFFDCE8FF), fontSize: 11, height: 1.4)),
      ])),
      OutlinedButton.icon(
        onPressed: load,
        icon: const Icon(Icons.refresh_rounded, size: 18),
        label: const Text('Refresh clients'),
        style: OutlinedButton.styleFrom(
          foregroundColor: Colors.white,
          side: const BorderSide(color: Colors.white70),
        ),
      ),
    ]),
  );
  Widget notice()=>Container(padding:const EdgeInsets.all(12),decoration:BoxDecoration(color:const Color(0xFFDCEBFF),borderRadius:BorderRadius.circular(11)),child:const Row(children:[Icon(Icons.info,color:blue),SizedBox(width:9),Expanded(child:Text('First come, first served — claim a new client to start managing the relationship.',style:TextStyle(color:navy,fontWeight:FontWeight.w700)))]));
  Widget kpis(bool mobile) {
    final data = [
      (_Tab.available, 'Available Clients', n('available'), Icons.groups, const Color(0xFF1676F3)),
      (_Tab.total, 'Total Clients', n('total'), Icons.verified_user, const Color(0xFF00AFC1)),
      (_Tab.today, "Today's Clients\n$selectedDateKey", n('today'), Icons.calendar_month, const Color(0xFF10A975)),
      (_Tab.onboarding, 'Accepted Clients', n('accepted'), Icons.rocket_launch, const Color(0xFF7955EA)),
      (_Tab.followups, 'Follow-up Clients', n('due'), Icons.schedule, const Color(0xFFF29928)),
      (_Tab.rejected, 'Rejected Clients', n('rejected'), Icons.cancel, const Color(0xFFEB506A)),
    ];
    return GridView.builder(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: mobile ? 2 : 6,
        mainAxisExtent: 122,
        crossAxisSpacing: 10,
        mainAxisSpacing: 10,
      ),
      itemCount: data.length,
      itemBuilder: (_, i) {
        final d = data[i];
        return InkWell(
          onTap: () => setState(() => tab = d.$1),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 220),
            padding: const EdgeInsets.all(13),
            decoration: BoxDecoration(
              gradient: LinearGradient(begin: Alignment.topLeft,end: Alignment.bottomRight,colors: tab == d.$1 ? [d.$5, Color.lerp(d.$5, Colors.black, .25)!] : [Color.lerp(d.$5, Colors.white, .83)!, Color.lerp(d.$5, Colors.white, .60)!]),
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: tab == d.$1 ? d.$5 : Colors.white, width: 2),
              boxShadow: tab == d.$1 ? [BoxShadow(color: d.$5.withValues(alpha: .38), blurRadius: 20, offset: const Offset(0, 9))] : [],
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(d.$4, color: tab == d.$1 ? Colors.white : d.$5),
                const Spacer(),
                Text('${d.$3}'.padLeft(2, '0'), style: TextStyle(fontSize: 22, fontWeight: FontWeight.w900, color: tab == d.$1 ? Colors.white : navy)),
                Text(d.$2, maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: tab == d.$1 ? Colors.white : navy)),
              ],
            ),
          ),
        );
      },
    );
  }
  Widget content(){final rows=shown;final list=Column(children:[tableHeader(),if(rows.isEmpty)Container(width:double.infinity,padding:const EdgeInsets.all(32),color:Colors.white,child:Text('No clients in $title.',textAlign:TextAlign.center,style:const TextStyle(color:muted))),...rows.map(row)]);final calendar=calendarPanel();return MediaQuery.sizeOf(context).width<900?Column(children:[list,const SizedBox(height:16),calendar]):Row(crossAxisAlignment:CrossAxisAlignment.start,children:[Expanded(child:list),const SizedBox(width:16),SizedBox(width:330,child:calendar)]);}
  Widget calendarPanel()=>Container(padding:const EdgeInsets.all(12),decoration:BoxDecoration(color:Colors.white,borderRadius:BorderRadius.circular(16),border:Border.all(color:line)),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[const Text('Select date',style:TextStyle(fontSize:16,fontWeight:FontWeight.w900,color:navy)),const SizedBox(height:4),Text(selectedDateKey,style:const TextStyle(fontSize:12,color:muted)),CalendarDatePicker(initialDate:selectedDate,firstDate:DateTime(2020),lastDate:DateTime.now().add(const Duration(days:365)),onDateChanged:selectDate)]));
  String get title=>switch(tab){_Tab.available=>'Available BDOP Clients',_Tab.total=>'All BDOP Clients',_Tab.mine=>'My Claimed Clients on $selectedDateKey',_Tab.today=>'Claimed Clients on $selectedDateKey',_Tab.followups=>'Follow-ups on $selectedDateKey',_Tab.onboarding=>'Onboarding Clients on $selectedDateKey',_Tab.rejected=>'Rejected Clients on $selectedDateKey'};
  Widget tableHeader()=>Container(padding:const EdgeInsets.all(13),decoration:const BoxDecoration(color:Colors.white,borderRadius:BorderRadius.vertical(top:Radius.circular(16))),child:Row(children:[Container(width:4,height:22,color:blue),const SizedBox(width:8),Expanded(child:Text(title,style:const TextStyle(fontWeight:FontWeight.w900,fontSize:18,color:navy))),SizedBox(width:160,child:TextField(onChanged:(v)=>setState(()=>query=v.toLowerCase()),decoration:const InputDecoration(isDense:true,prefixIcon:Icon(Icons.search),hintText:'Search...')))]));
  String cardDetail(Map<String,dynamic> c)=>switch(tab){_Tab.available||_Tab.total=>'${c['contact_person']??'No contact'} • ${c['phone']??'No phone'} • ${c['industry']??'BDOP'}',_Tab.mine=>'Claimed by ${c['claimed_by_name']??'employee'} • ${c['claimed_at']??'Date unavailable'}',_Tab.today=>'Claimed today • ${c['claimed_at']??''}',_Tab.followups=>'Next follow-up: ${c['next_followup']??'Not scheduled'}',_Tab.onboarding=>'${c['status']} • ${c['onboarded_at']??c['accepted_at']??''}',_Tab.rejected=>'${c['rejection_category']??'Rejected'} • ${c['rejection_reason']??''}'};
  bool enabled(dynamic value)=>value==true||value==1||value=='1';
  String journey(Map<String,dynamic> c)=>['Login','Public Audit','Account Connected','Report Downloaded'].asMap().entries.where((e)=>enabled(c[['has_logged_in','has_public_audit','has_connected_account','has_downloaded_report'][e.key]])).map((e)=>e.value).join(' · ');
  Widget row(Map<String,dynamic> c){final available=c['status']=='AVAILABLE',steps=journey(c);return Container(width:double.infinity,padding:const EdgeInsets.all(12),decoration:const BoxDecoration(color:Colors.white,border:Border(top:BorderSide(color:line))),child:Row(children:[CircleAvatar(backgroundColor:const Color(0xFFE6F0FF),child:Text('${c['company_name']??'C'}'[0],style:const TextStyle(color:blue,fontWeight:FontWeight.w900))),const SizedBox(width:10),Expanded(flex:3,child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text('${c['company_name']??'Client'}',style:const TextStyle(fontWeight:FontWeight.w800,color:navy)),Text(cardDetail(c),maxLines:2,overflow:TextOverflow.ellipsis,style:const TextStyle(fontSize:11,color:muted)),if(steps.isNotEmpty)Text(steps,maxLines:1,overflow:TextOverflow.ellipsis,style:const TextStyle(fontSize:10,color:blue,fontWeight:FontWeight.w700))])),Column(crossAxisAlignment:CrossAxisAlignment.end,children:[badge('${c['status']}'.replaceAll('_',' '),available?Colors.green:blue),if(c['bdop_lifecycle_status']!=null)...[const SizedBox(height:4),badge('${c['bdop_lifecycle_status']}'.replaceAll('_',' '),c['bdop_lifecycle_status']=='ARCHIVED'?Colors.grey:Colors.deepPurple)]]),const SizedBox(width:8),available?FilledButton.icon(onPressed:()=>claim(c),icon:const Icon(Icons.bolt,size:16),label:const Text('Claim')):OutlinedButton.icon(onPressed:()=>details(c),icon:const Icon(Icons.visibility,size:16),label:const Text('Details & Feedback'))]));}
  Widget badge(String s,Color c)=>Container(padding:const EdgeInsets.symmetric(horizontal:8,vertical:5),decoration:BoxDecoration(color:c.withValues(alpha:.12),borderRadius:BorderRadius.circular(20)),child:Text(s,style:TextStyle(fontSize:10,color:c,fontWeight:FontWeight.w800)));
  Widget empty(String s)=>Container(padding:const EdgeInsets.all(50),child:Column(children:[const Icon(Icons.cloud_off,size:38,color:muted),Text(s),TextButton(onPressed:load,child:const Text('Try again'))]));
  Future<void> claim(Map<String,dynamic> c)async{final yes=await showDialog<bool>(context:context,builder:(_)=>AlertDialog(title:const Text('Claim client?'),content:Text('Claim ${c['company_name']}? Other employees will no longer be able to claim it.'),actions:[TextButton(onPressed:()=>Navigator.pop(context),child:const Text('Cancel')),FilledButton(onPressed:()=>Navigator.pop(context,true),child:const Text('Claim'))]));if(yes==true)run(()=>post('${c['id']}/claim'),'Client claimed successfully.');}
  Future<void> details(Map<String,dynamic> c)async{final r=await http.get(Uri.parse('${ApiConfig.baseUrl}/bdop-clients/${c['id']}'),headers:headers);if(r.statusCode!=200){snack('Unable to open client details.',bad:true);return;}if(!mounted)return;final d=jsonDecode(r.body)['data'];showModalBottomSheet(context:context,isScrollControlled:true,builder:(_)=>_Details(data:Map<String,dynamic>.from(d),action:(a)=>action(c,a)));}
  Future<void> action(Map<String,dynamic> c,String a)async{final result=await showDialog<Map<String,dynamic>>(context:context,builder:(_)=>_Action(action:a));if(result==null)return;run(()async{if(a=='call')await post('${c['id']}/activity',result);else if(a=='followup')await post('${c['id']}/followups',result);else if(a=='accept'||a=='reject')await post('${c['id']}/decision',{'type':a,...result});else await post('${c['id']}/onboard');},'Client update saved.');}
}
class _Details extends StatelessWidget{const _Details({required this.data,required this.action});final Map<String,dynamic> data;final ValueChanged<String> action;bool enabled(dynamic value)=>value==true||value==1||value=='1';String detail(dynamic value)=>value==null||'$value'.trim().isEmpty?'Not available':'$value';@override Widget build(BuildContext context){final c=Map<String,dynamic>.from(data['client']??{});final list=List.from(data['activities']??[]);final journey=<String, bool>{'Login':enabled(c['has_logged_in']),'Public Audit':enabled(c['has_public_audit']),'Account Connected':enabled(c['has_connected_account']),'Report Downloaded':enabled(c['has_downloaded_report'])};final completedJourney=journey.entries.where((entry)=>entry.value).toList();return SafeArea(child:Padding(padding:const EdgeInsets.all(22),child:SingleChildScrollView(child:Column(crossAxisAlignment:CrossAxisAlignment.start,mainAxisSize:MainAxisSize.min,children:[Text('${c['company_name']}',style:const TextStyle(fontSize:23,fontWeight:FontWeight.w900,color:Color(0xFF102957))),const SizedBox(height:12),Container(width:double.infinity,padding:const EdgeInsets.all(12),decoration:BoxDecoration(color:const Color(0xFFF5F8FF),borderRadius:BorderRadius.circular(12)),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[const Text('Contact details',style:TextStyle(fontWeight:FontWeight.w900,color:Color(0xFF102957))),const SizedBox(height:6),Text('Contact person: ${detail(c['contact_person'])}'),Text('Phone: ${detail(c['phone'])}'),Text('Email: ${detail(c['email'])}'),if(detail(c['website'])!='Not available')Text('Website: ${detail(c['website'])}'),if(detail(c['industry'])!='Not available')Text('Industry: ${detail(c['industry'])}')])) ,const SizedBox(height:10),Text('BDOP client ID: ${c['bdop_client_id']??'—'}${c['bdop_business_id']==null?'':'  •  Business ID: ${c['bdop_business_id']}'}',style:const TextStyle(fontSize:11,color:Color(0xFF64748B))),if(c['bdop_status']!=null)Text('BDOP status: ${c['bdop_status']}',style:const TextStyle(fontSize:11,color:Color(0xFF64748B))),if(completedJourney.isNotEmpty)...[const SizedBox(height:10),Wrap(spacing:6,runSpacing:6,children:completedJourney.map((entry)=>Chip(avatar:const Icon(Icons.check_circle,size:16,color:Colors.green),label:Text(entry.key))).toList())],const SizedBox(height:14),Wrap(spacing:8,runSpacing:8,children:[OutlinedButton(onPressed:()=>action('call'),child:const Text('Add call')),OutlinedButton(onPressed:()=>action('followup'),child:const Text('Follow-up')),FilledButton(style:FilledButton.styleFrom(backgroundColor:Colors.green),onPressed:()=>action('accept'),child:const Text('Accept')),FilledButton(style:FilledButton.styleFrom(backgroundColor:Colors.red),onPressed:()=>action('reject'),child:const Text('Reject')),if(data['status']=='ACCEPTED')FilledButton(onPressed:()=>action('onboard'),child:const Text('Complete onboarding'))]),const SizedBox(height:16),const Text('Call & interaction history',style:TextStyle(fontWeight:FontWeight.w900)),if(list.isEmpty)const Padding(padding:EdgeInsets.only(top:8),child:Text('No calls recorded yet.'))else...list.map((a)=>ListTile(contentPadding:EdgeInsets.zero,leading:const Icon(Icons.call,color:Color(0xFF075BE8)),title:Text('${a['outcome']}'),subtitle:Text('${a['discussion_notes']??a['next_action']??''}')))]))));}}
class _Action extends StatefulWidget{const _Action({required this.action});final String action;@override State<_Action> createState()=>_ActionState();}
class _ActionState extends State<_Action>{final form=GlobalKey<FormState>(),one=TextEditingController(),two=TextEditingController(),three=TextEditingController();String choice='Connected';@override void initState(){super.initState();choice=widget.action=='reject'?'Budget Issue':widget.action=='accept'?'Digital Marketing':widget.action=='followup'?'Phone Call':'Connected';}@override void dispose(){one.dispose();two.dispose();three.dispose();super.dispose();}@override Widget build(BuildContext context){final a=widget.action,follow=a=='followup',reject=a=='reject',accept=a=='accept';final values=reject?['Budget Issue','Not Interested','Already Working With Another Agency','Service Not Required','No Response After Multiple Attempts','Business Closed','Invalid Contact','Other']:accept?['Digital Marketing','Website Development','Social Media Management']:follow?['Phone Call','WhatsApp','Email','Meeting']:['Connected','No Answer','Busy','Call Back Requested','Invalid Number'];return AlertDialog(title:Text(reject?'Reject Client':accept?'Customer Accepted':follow?'Schedule Follow-up':'Add Call Activity'),content:Form(key:form,child:Column(mainAxisSize:MainAxisSize.min,children:[DropdownButtonFormField(value:choice,items:values.map((x)=>DropdownMenuItem(value:x,child:Text(x))).toList(),onChanged:(v)=>setState(()=>choice='$v')),const SizedBox(height:8),TextFormField(controller:one,decoration:InputDecoration(labelText:reject?'Detailed reason *':follow?'Follow-up reason *':accept?'Package selected':'Discussion notes'),validator:(v)=>(reject||follow)&&v!.isEmpty?'Required':null),const SizedBox(height:8),TextFormField(controller:two,decoration:InputDecoration(labelText:reject?'Customer feedback':accept?'Expected start date (YYYY-MM-DD)':follow?'Discussion notes':'Next action')),if(reject||accept)TextFormField(controller:three,decoration:InputDecoration(labelText:reject?'Employee remarks':'Confirmation notes'))])),actions:[TextButton(onPressed:()=>Navigator.pop(context),child:const Text('Cancel')),FilledButton(onPressed:(){if(!form.currentState!.validate())return;final d=<String,dynamic>{};if(follow)d.addAll({'followupAt':DateTime.now().add(const Duration(days:1)).toIso8601String(),'type':choice,'reason':one.text,'discussionNotes':two.text});else if(reject)d.addAll({'category':choice,'reason':one.text,'customerFeedback':two.text,'employeeRemarks':three.text});else if(accept)d.addAll({'serviceName':choice,'packageName':one.text,'expectedStartDate':two.text.isEmpty?null:two.text,'confirmationNotes':three.text});else d.addAll({'outcome':choice,'discussionNotes':one.text,'nextAction':two.text});Navigator.pop(context,d);},child:Text(follow?'Schedule':'Save'))]);}}
