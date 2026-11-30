// SPDX-FileCopyrightText: Copyright (C) 2013-2026 Software Radio Systems Limited
// SPDX-License-Identifier: AGPL-3.0-or-later

#include "srsenb/hdr/enb.h"
#include "srsenb/test/rrc/test_helpers.h"
#include "srsran/common/test_common.h"

using namespace asn1::rrc;

using ul_dcch_type = ul_dcch_msg_type_c::c1_c_::types;
using dl_dcch_type = dl_dcch_msg_type_c::c1_c_::types;

namespace {

const uint16_t rnti = 0x46;
const uint32_t srb1 = srb_to_lcid(lte_srb::srb1);
const uint32_t srb2 = srb_to_lcid(lte_srb::srb2);

class s1ap_security_dummy : public test_dummies::s1ap_mobility_dummy
{
public:
  uint32_t nof_nas_pdus        = 0;
  uint32_t nof_reconf_complete = 0;

  void write_pdu(uint16_t rnti_, srsran::unique_byte_buffer_t pdu) override { nof_nas_pdus++; }
  void notify_rrc_reconf_complete(uint16_t rnti_) override { nof_reconf_complete++; }
};

// Brings one UE to the point where the eNB has sent the SecurityModeCommand.
struct security_mode_tester {
  srsran::task_scheduler            task_sched;
  rrc_cfg_t                         cfg;
  enb_bearer_manager                bearers;
  srsenb::rrc                       rrc{&task_sched, bearers};
  mac_dummy                         mac;
  rlc_dummy                         rlc;
  test_dummies::pdcp_mobility_dummy pdcp;
  phy_dummy                         phy;
  s1ap_security_dummy               s1ap;
  gtpu_dummy                        gtpu;

  int start()
  {
    srsenb::all_args_t args;
    TESTASSERT(test_helpers::parse_default_cfg(&cfg, args) == SRSRAN_SUCCESS);
    rrc.init(cfg, &phy, &mac, &rlc, &pdcp, &s1ap, &gtpu);

    sched_interface::ue_cfg_t ue_cfg = {};
    ue_cfg.supported_cc_list.resize(1);
    ue_cfg.supported_cc_list[0].active     = true;
    ue_cfg.supported_cc_list[0].enb_cc_idx = 0;
    rrc.add_user(rnti, ue_cfg);
    TESTASSERT(test_helpers::bring_rrc_to_security_mode_state(rrc, *task_sched.get_timer_handler(), rnti) ==
               SRSRAN_SUCCESS);

    // The eNB sends the SecurityModeCommand with DL integrity protection. PDCP reports the UL MAC-I check.
    TESTASSERT(last_dl_dcch_type() == dl_dcch_type::security_mode_cmd);
    TESTASSERT(pdcp.bearers[rnti][srb1].integrity_direction == srsran::DIRECTION_TX);
    TESTASSERT(pdcp.bearers[rnti][srb1].rx_integrity_report);
    TESTASSERT(not pdcp.bearers[rnti][srb1].enable_encryption);
    return SRSRAN_SUCCESS;
  }

  int send_ul_dcch(const ul_dcch_msg_s& msg, bool integrity_verified)
  {
    srsran::unique_byte_buffer_t pdu = srsran::make_byte_buffer();
    TESTASSERT(pdu != nullptr);
    asn1::bit_ref bref(pdu->msg, pdu->get_tailroom());
    TESTASSERT(msg.pack(bref) == asn1::SRSASN_SUCCESS);
    pdu->N_bytes               = bref.distance_bytes();
    pdu->md.integrity_verified = integrity_verified;
    rrc.write_pdu(rnti, srb1, std::move(pdu));
    task_sched.get_timer_handler()->step_all();
    rrc.tti_clock();
    return SRSRAN_SUCCESS;
  }

  dl_dcch_type last_dl_dcch_type()
  {
    dl_dcch_msg_s msg;
    if (pdcp.last_sdu.sdu == nullptr or not test_helpers::unpack_asn1(msg, srsran::make_span(pdcp.last_sdu.sdu))) {
      return dl_dcch_type::nulltype;
    }
    return msg.msg.c1().type();
  }

  bool is_released() const { return s1ap.last_released_rnti == rnti; }
};

ul_dcch_msg_s make_ul_dcch(ul_dcch_type type)
{
  ul_dcch_msg_s msg;
  auto&         c1 = msg.msg.set_c1();
  switch (type) {
    case ul_dcch_type::security_mode_complete:
      c1.set_security_mode_complete().crit_exts.set_security_mode_complete_r8();
      break;
    case ul_dcch_type::security_mode_fail:
      c1.set_security_mode_fail().crit_exts.set_security_mode_fail_r8();
      break;
    case ul_dcch_type::ul_info_transfer: {
      const uint8_t nas_pdu[] = {0x27, 0x01, 0x02, 0x03, 0x04, 0x05, 0x07, 0x4a};
      auto&         nas =
          c1.set_ul_info_transfer().crit_exts.set_c1().set_ul_info_transfer_r8().ded_info_type.set_ded_info_nas();
      nas.resize(sizeof(nas_pdu));
      std::copy(std::begin(nas_pdu), std::end(nas_pdu), nas.data());
      break;
    }
    case ul_dcch_type::rrc_conn_setup_complete:
      c1.set_rrc_conn_setup_complete().crit_exts.set_c1().set_rrc_conn_setup_complete_r8();
      break;
    case ul_dcch_type::rrc_conn_reest_complete:
      c1.set_rrc_conn_reest_complete().crit_exts.set_rrc_conn_reest_complete_r8();
      break;
    case ul_dcch_type::rrc_conn_recfg_complete:
      c1.set_rrc_conn_recfg_complete().crit_exts.set_rrc_conn_recfg_complete_r8();
      break;
    case ul_dcch_type::ue_cap_info:
      c1.set_ue_cap_info().crit_exts.set_c1().set_ue_cap_info_r8();
      break;
    case ul_dcch_type::meas_report:
      c1.set_meas_report().crit_exts.set_c1().set_meas_report_r8();
      break;
    case ul_dcch_type::ue_info_resp_r9:
      c1.set_ue_info_resp_r9().crit_exts.set_c1().set_ue_info_resp_r9();
      break;
    default:
      srsran_terminate("Unsupported UL-DCCH message type in test");
  }
  return msg;
}

int test_security_mode_complete(bool integrity_verified)
{
  printf("\n===== TEST: test_security_mode_complete(integrity_verified=%d) =====\n", integrity_verified);
  security_mode_tester tester;
  TESTASSERT(tester.start() == SRSRAN_SUCCESS);

  tester.send_ul_dcch(make_ul_dcch(ul_dcch_type::security_mode_complete), integrity_verified);

  if (integrity_verified) {
    // The eNB starts the UL integrity check and encryption and continues with the UE capability enquiry.
    TESTASSERT(tester.pdcp.bearers[rnti][srb1].integrity_direction == srsran::DIRECTION_TXRX);
    TESTASSERT(tester.pdcp.bearers[rnti][srb1].enable_encryption);
    TESTASSERT(tester.last_dl_dcch_type() == dl_dcch_type::ue_cap_enquiry);
    TESTASSERT(not tester.is_released());
  } else {
    // The eNB drops the message and releases the UE.
    TESTASSERT(tester.pdcp.bearers[rnti][srb1].integrity_direction == srsran::DIRECTION_TX);
    TESTASSERT(not tester.pdcp.bearers[rnti][srb1].enable_encryption);
    TESTASSERT(tester.last_dl_dcch_type() == dl_dcch_type::security_mode_cmd);
    TESTASSERT(tester.is_released());
  }
  return SRSRAN_SUCCESS;
}

// The UE sends a ULInformationTransfer message without integrity protection before it gets the SecurityModeCommand.
int test_ul_info_transfer_without_integrity()
{
  printf("\n===== TEST: test_ul_info_transfer_without_integrity() =====\n");
  security_mode_tester tester;
  TESTASSERT(tester.start() == SRSRAN_SUCCESS);
  uint32_t nof_nas_pdus = tester.s1ap.nof_nas_pdus;

  // The eNB sends the NAS PDU to the MME and keeps the UE.
  tester.send_ul_dcch(make_ul_dcch(ul_dcch_type::ul_info_transfer), false);
  TESTASSERT(tester.s1ap.nof_nas_pdus == nof_nas_pdus + 1);
  TESTASSERT(not tester.is_released());

  // The security mode procedure completes.
  tester.send_ul_dcch(make_ul_dcch(ul_dcch_type::security_mode_complete), true);
  TESTASSERT(tester.pdcp.bearers[rnti][srb1].integrity_direction == srsran::DIRECTION_TXRX);
  TESTASSERT(tester.last_dl_dcch_type() == dl_dcch_type::ue_cap_enquiry);
  TESTASSERT(not tester.is_released());
  return SRSRAN_SUCCESS;
}

int test_security_mode_failure()
{
  printf("\n===== TEST: test_security_mode_failure() =====\n");
  security_mode_tester tester;
  TESTASSERT(tester.start() == SRSRAN_SUCCESS);

  // The UE sends the SecurityModeFailure message without integrity protection. The eNB releases the UE.
  tester.send_ul_dcch(make_ul_dcch(ul_dcch_type::security_mode_fail), false);
  TESTASSERT(not tester.pdcp.bearers[rnti][srb1].enable_encryption);
  TESTASSERT(tester.is_released());
  return SRSRAN_SUCCESS;
}

// The eNB ignores security mode answers after the end of the procedure.
int test_security_mode_answer_after_completion()
{
  printf("\n===== TEST: test_security_mode_answer_after_completion() =====\n");
  security_mode_tester tester;
  TESTASSERT(tester.start() == SRSRAN_SUCCESS);
  tester.send_ul_dcch(make_ul_dcch(ul_dcch_type::security_mode_complete), true);
  TESTASSERT(tester.last_dl_dcch_type() == dl_dcch_type::ue_cap_enquiry);

  tester.pdcp.last_sdu.sdu = nullptr;
  tester.send_ul_dcch(make_ul_dcch(ul_dcch_type::security_mode_complete), true);
  TESTASSERT(tester.pdcp.last_sdu.sdu == nullptr);
  tester.send_ul_dcch(make_ul_dcch(ul_dcch_type::security_mode_fail), true);
  TESTASSERT(not tester.is_released());
  return SRSRAN_SUCCESS;
}

// The eNB drops every other message without a valid MAC-I while the security mode procedure runs.
int test_other_msg_without_integrity(ul_dcch_type type)
{
  printf("\n===== TEST: test_other_msg_without_integrity(%s) =====\n", type.to_string());
  security_mode_tester tester;
  TESTASSERT(tester.start() == SRSRAN_SUCCESS);
  uint32_t nof_nas_pdus = tester.s1ap.nof_nas_pdus;

  tester.send_ul_dcch(make_ul_dcch(type), false);

  // The eNB releases the UE and handles the message in no other way.
  TESTASSERT(tester.is_released());
  TESTASSERT(tester.last_dl_dcch_type() == dl_dcch_type::security_mode_cmd);
  TESTASSERT(tester.pdcp.bearers[rnti].count(srb2) == 0);
  TESTASSERT(tester.s1ap.nof_nas_pdus == nof_nas_pdus);
  TESTASSERT(tester.s1ap.nof_reconf_complete == 0);
  TESTASSERT(tester.pdcp.bearers[rnti][srb1].integrity_direction == srsran::DIRECTION_TX);
  TESTASSERT(not tester.pdcp.bearers[rnti][srb1].enable_encryption);
  return SRSRAN_SUCCESS;
}

} // namespace

int main(int argc, char** argv)
{
  srslog::init();

  if (argc < 3) {
    argparse::usage(argv[0]);
    return -1;
  }
  argparse::parse_args(argc, argv);

  TESTASSERT(test_security_mode_complete(true) == SRSRAN_SUCCESS);
  TESTASSERT(test_security_mode_complete(false) == SRSRAN_SUCCESS);
  TESTASSERT(test_ul_info_transfer_without_integrity() == SRSRAN_SUCCESS);
  TESTASSERT(test_security_mode_failure() == SRSRAN_SUCCESS);
  TESTASSERT(test_security_mode_answer_after_completion() == SRSRAN_SUCCESS);
  for (ul_dcch_type type : {ul_dcch_type::rrc_conn_setup_complete,
                            ul_dcch_type::rrc_conn_reest_complete,
                            ul_dcch_type::rrc_conn_recfg_complete,
                            ul_dcch_type::ue_cap_info,
                            ul_dcch_type::meas_report,
                            ul_dcch_type::ue_info_resp_r9}) {
    TESTASSERT(test_other_msg_without_integrity(type) == SRSRAN_SUCCESS);
  }

  srslog::flush();

  printf("\nSuccess\n");

  return SRSRAN_SUCCESS;
}
